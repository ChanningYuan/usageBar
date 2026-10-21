import Foundation

public enum LedgerPersistenceResult: Sendable, Equatable {
    case memoryOnly, missing, loaded(Int), saved(Int), unchanged, deferred
    case blocked(ScanFailure), failed(ScanFailure)

    public var failure: ScanFailure? {
        switch self {
        case .blocked(let value), .failed(let value): return value
        default: return nil
        }
    }
}

/// 全局 mtime 增量缓存。
///
/// - 内存：所有 Provider 共享一份 `[String: FileCacheEntry]` 索引（key = filePath）
/// - 持久化：进程退出 / 手动 save 时写到磁盘 JSON
///
/// 用法：
/// ```swift
/// let entry = await FileMtimeCache.shared.lookup(filePath: url.path, mtime: mtime, size: size)
/// if let entry { /* 缓存命中，用 entry.records */ }
/// else { /* 重新解析文件后调 store(...) */ }
/// ```
public actor FileMtimeCache {
    public static let shared = FileMtimeCache(persistenceURL: diskPath, automaticallySaves: true)

    private var entries: [String: FileCacheEntry] = [:]
    private var loadedFromDisk = false
    private let persistenceURL: URL?
    private let automaticallySaves: Bool
    private var writeBlockedBy: ScanFailure?
    private var dirty = false
    private var pendingSave: Task<Void, Never>?
    public private(set) var loadResult: LedgerPersistenceResult = .memoryOnly
    public private(set) var saveResult: LedgerPersistenceResult = .memoryOnly

    /// Standalone instances are memory-only unless a destination is explicitly supplied.
    /// Tests can therefore never write the user's real ledger by constructing FileMtimeCache().
    public init(persistenceURL: URL? = nil, automaticallySaves: Bool = false) {
        self.persistenceURL = persistenceURL
        self.automaticallySaves = automaticallySaves
    }

    /// 查缓存。mtime 和 size 都对得上才返回，否则返回 nil（让调用方重新解析）。
    /// 带精确修改时间的条目（0.3.49 起写入）精确比较，同一秒内写了同样长度也认得出来；
    /// 0.3.48 及以前写的条目只存到秒（ISO 8601 不带小数），沿用原来的 1 秒容差——
    /// 精确比较会让升级后每个文件都对不上、全部重读（2026-10-16 本机实测 58/58 个源文件、215.8 MB）。
    /// size 必须完全相等（文件内容有变化时 size 一般也变）。
    public func lookup(filePath: String, mtime: Date, size: Int) -> FileCacheEntry? {
        guard let entry = entries[filePath] else { return nil }
        if let precise = entry.preciseModificationTime {
            guard precise == mtime.timeIntervalSince1970 else { return nil }
        } else {
            guard abs(entry.mtime.timeIntervalSince1970 - mtime.timeIntervalSince1970) < 1.0 else { return nil }
        }
        guard entry.size == size else { return nil }
        ScanContext.current?.cacheHit()
        return entry
    }

    /// 缓存未命中时，调用方解析完文件后塞回来
    @discardableResult
    public func store(_ entry: FileCacheEntry) -> Bool {
        storeBatch([entry])
    }

    /// Commit related totals/details and key replacements together, with no suspension point.
    /// Cancellation rejects new partial work, but never prevents saving entries committed earlier.
    @discardableResult
    public func storeBatch(_ newEntries: [FileCacheEntry], removing paths: [String] = []) -> Bool {
        guard mayMutateForCurrentScan else { return false }
        if persistenceURL != nil && !loadedFromDisk { loadFromDisk() }
        var changed = false
        for path in paths where entries[path] != nil {
            entries.removeValue(forKey: path)
            changed = true
        }
        for entry in newEntries where entries[entry.filePath] != entry {
            entries[entry.filePath] = entry
            changed = true
        }
        if changed { didMutate() }
        return true
    }

    private var mayMutateForCurrentScan: Bool {
        !Task.isCancelled && (ScanContext.current?.canCommitCurrentRead ?? true)
    }

    private func didMutate() {
        dirty = true
        scheduleSave()
    }

    /// 取所有缓存条目（聚合 StatRecord 时用）
    public func allEntries() -> [FileCacheEntry] {
        Array(entries.values)
    }

    /// 按 key 精确删一条。给 Codex 用：同一个 rollout 文件在「fork（key#fork）」与「非 fork（key）」两种身份间
    /// 切换时（父会话出现 / 消失），写新身份的条目前先删掉旧身份那条，避免同一文件在账本里算两遍（v0.3.40）。
    public func removeEntry(forPath filePath: String) {
        guard mayMutateForCurrentScan else { return }
        if entries.removeValue(forKey: filePath) != nil { didMutate() }
    }

    /// 按 key 精确取一条（不校验 mtime/size）。给 provider 读自己写进账本的**标记类合成条目**用
    /// （如 Codex 的账本算法版本标记，v0.3.39），不要拿它绕过 `lookup` 的 mtime 校验读真实文件条目。
    public func entry(forPath filePath: String) -> FileCacheEntry? {
        entries[filePath]
    }

    /// 取某 provider 的全部**明细**条目（详情页聚合用，v0.3.33 起）。
    ///
    /// 详情页从这里取数，不再实时重扫源日志——源文件被清理 / 读不到也不影响展示，
    /// 且与主列表同源，天然不会出现 issue #8 的「列表有量、详情空」。
    public func details(forProvider providerId: String) -> [FileDetailRecord] {
        entries.values.flatMap { $0.details }.filter { $0.provider == providerId }
    }

    /// 该 provider 是否有任何明细（用于区分「真没用过」和「历史数据无明细」）。
    public func hasDetails(forProvider providerId: String) -> Bool {
        entries.values.contains { $0.details.contains { $0.provider == providerId } }
    }

    /// 清理已经从磁盘消失的文件缓存（避免无限增长）
    ///
    /// ⚠️ 注意:当前聚合走各 provider 的 findFiles(只看现存文件),缓存仅作「按 path 的解析提速」,
    /// 并非历史账本。是否清理孤儿条目取决于「缓存是否要当持久账本」这个尚未拍板的设计决策
    /// (见 README「持久账本」TODO)。在拍板前不接入此方法,保持现状(零调用)。
    public func purgeStale(existingPaths: Set<String>) {
        guard mayMutateForCurrentScan else { return }
        let before = entries.count
        entries = entries.filter { existingPaths.contains($0.key) }
        if entries.count != before { didMutate() }
    }

    /// **定向删除**账本条目，返回删掉的条数。
    ///
    /// ⚠️ 账本是持久账本，删了就没了、源日志多半也已被 AI 工具自己清理，**不可恢复**。
    /// 只在「计量口径变更，历史条目按新口径本就不该存在」时用——v0.3.35 的
    /// 「Qoder CLI 只记交互式用量」就是这种情况：口径改了，旧的 SDK 调用用量必须清掉，
    /// 否则主列表会一直挂着一笔按新口径不该算的数，而且它永远不会被覆盖（不再有人写它）。
    ///
    /// 不要拿它做「清理孤儿条目」——那正是 `purgeStale` 刻意零调用的原因（见上）。
    @discardableResult
    public func remove(where shouldRemove: (FileCacheEntry) -> Bool) -> Int {
        guard mayMutateForCurrentScan else { return 0 }
        let before = entries.count
        entries = entries.filter { !shouldRemove($0.value) }
        if entries.count != before { didMutate() }
        return before - entries.count
    }

    public func count() -> Int {
        entries.count
    }

    // MARK: - 持久化

    /// 磁盘 cache 文件路径
    public static var diskPath: URL {
        let fm = FileManager.default
        let dir = UsageRuntime.stateDirectory
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("file-cache.json")
    }

    /// 启动时从磁盘读 cache（只能调一次，第二次起跳过）
    @discardableResult
    public func loadFromDisk() -> LedgerPersistenceResult {
        guard !loadedFromDisk else { return loadResult }
        loadedFromDisk = true
        guard let url = persistenceURL else { return .memoryOnly }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            // Inspect the version before decoding entries: future/old formats must not be
            // mistaken for an empty ledger, and the original bytes must remain untouched.
            struct Header: Decodable { let schemaVersion: Int }
            let header = try decoder.decode(Header.self, from: data)
            guard header.schemaVersion == PersistedCache.currentSchemaVersion else {
                writeBlockedBy = .cacheIncompatible
                loadResult = .blocked(.cacheIncompatible)
                return loadResult
            }
            let persisted = try decoder.decode(PersistedCache.self, from: data)
            guard persisted.schemaVersion == PersistedCache.currentSchemaVersion else {
                writeBlockedBy = .cacheIncompatible
                loadResult = .blocked(.cacheIncompatible)
                return loadResult
            }
            for entry in persisted.entries {
                entries[entry.filePath] = entry
            }
            loadResult = .loaded(persisted.entries.count)
        } catch {
            let category = ScanFailure.classify(error)
            if category == .sourceMissing {
                loadResult = .missing
            } else {
                let failure: ScanFailure = category == .permissionDenied ? .permissionDenied : .cacheUnreadable
                writeBlockedBy = failure
                loadResult = .blocked(failure)
            }
        }
        return loadResult
    }

    private var lastSaveAttemptAt: Date?

    /// Triggered by complete-entry commits, not by another provider happening to finish.
    /// The interval is a write throttle, not a promise about the amount of recoverable work.
    @discardableResult
    public func saveToDiskThrottled(minInterval: TimeInterval = 5) -> LedgerPersistenceResult {
        if let last = lastSaveAttemptAt, Date().timeIntervalSince(last) < minInterval {
            scheduleSave()
            return .deferred
        }
        return saveToDisk()
    }

    private func scheduleSave() {
        guard automaticallySaves, persistenceURL != nil, pendingSave == nil,
              dirty, writeBlockedBy == nil else { return }
        let delay = max(0, 5 - Date().timeIntervalSince(lastSaveAttemptAt ?? .distantPast))
        // Detached work does not inherit a cancelled reader's task or diagnostics context.
        // Encoding occurs on this actor's executor, never on the main/UI actor.
        pendingSave = Task.detached(priority: .utility) { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self?.performScheduledSave()
        }
    }

    private func performScheduledSave() {
        pendingSave = nil
        saveToDisk()
    }

    /// Explicitly flush confirmed entries at the end of a scan or before termination.
    /// This intentionally works after cancellation: it never adds the incomplete current file.
    @discardableResult
    public func saveToDisk() -> LedgerPersistenceResult {
        pendingSave?.cancel()
        pendingSave = nil
        guard let url = persistenceURL else { saveResult = .memoryOnly; return saveResult }
        if !loadedFromDisk { loadFromDisk() }
        if let failure = writeBlockedBy { saveResult = .blocked(failure); return saveResult }
        guard dirty else { saveResult = .unchanged; return saveResult }
        lastSaveAttemptAt = Date()
        let snapshot = PersistedCache(entries: Array(entries.values))
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            dirty = false
            saveResult = .saved(snapshot.entries.count)
        } catch {
            saveResult = .failed(.saveFailed)
            ScanContext.current?.recordWarning(.saveFailed)
        }
        return saveResult
    }
}
