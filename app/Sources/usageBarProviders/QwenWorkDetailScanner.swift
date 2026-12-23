import Foundation
import SQLite3
import usageBarCore

struct QwenWorkSessionMeta: Sendable, Equatable, Codable {
    var databaseTitle: String?
    var customTitle: String?
    var aiTitle: String?
    var firstUserText: String?
    var cwd: String?
    var lastActivity: Date = .distantPast

    var resolvedTitle: String {
        databaseTitle
            ?? customTitle
            ?? aiTitle
            ?? firstUserText
            ?? cwd.map { ($0 as NSString).lastPathComponent }
            ?? "(无标题会话)"
    }

    mutating func merge(_ other: QwenWorkSessionMeta) {
        databaseTitle = other.databaseTitle ?? databaseTitle
        customTitle = other.customTitle ?? customTitle
        aiTitle = other.aiTitle ?? aiTitle
        firstUserText = firstUserText ?? other.firstUserText
        cwd = cwd ?? other.cwd
        lastActivity = max(lastActivity, other.lastActivity)
    }
}

/// 千问办公详情扫描器。
///
/// token 仍来自 `QwenWorkSegmentParser`（与主列表完全同源同口径）；会话标题只把
/// `agents.db` / transcript 当元数据补充，绝不从数据库的 context snapshot 取 token。
public actor QwenWorkDetailScanner {
    public static let shared = QwenWorkDetailScanner(checkpointDirectory:
        UsageRuntime.stateDirectory.appendingPathComponent("scan-checkpoints"),
        creditContextURL: UsageRuntime.stateDirectory.appendingPathComponent("qwen-credit-context.json"))

    private let sessionsRoot: URL
    private let projectsRoot: URL
    private let databasePath: String?
    private let billingStore: QwenWorkBillingStore
    private let checkpoints: ScanCheckpointStore
    private let creditContextURL: URL?

    /// Only confirmed session timing/title is retained here. No token totals or billing amounts:
    /// those continue to come from the historical ledger and billing store respectively.
    private struct CreditSessionContext: Codable, Equatable {
        var first: Date
        var last: Date
        var title: String
        var lastActivity: Date
    }

    private struct CreditContextFile: Codable {
        let version: Int
        let sessions: [String: CreditSessionContext]
    }

    private var creditContexts: [String: CreditSessionContext] = [:]
    private var creditContextsLoaded = false

    private struct MetaCacheEntry {
        let mtime: Date
        let size: Int
        let metas: [String: QwenWorkSessionMeta]
    }

    private var transcriptCache: [String: MetaCacheEntry] = [:]
    private var databaseCache: MetaCacheEntry?

    public init(
        sessionsRoot: URL = UsageRuntime.sourceHomeDirectory
            .appendingPathComponent(".qwenworkcn/logs/sessions"),
        projectsRoot: URL = UsageRuntime.sourceHomeDirectory
            .appendingPathComponent(".qwenworkcn/projects"),
        databasePath: String? = UsageRuntime.sourceHomeDirectory
            .appendingPathComponent("Library/Application Support/QwenWorkCN/data/agents.db").path,
        billingStore: QwenWorkBillingStore = .shared,
        checkpointDirectory: URL? = nil,
        creditContextURL: URL? = nil
    ) {
        self.sessionsRoot = sessionsRoot
        self.projectsRoot = projectsRoot
        self.databasePath = databasePath
        self.billingStore = billingStore
        checkpoints = ScanCheckpointStore(directory: checkpointDirectory)
        self.creditContextURL = creditContextURL
    }

    /// Decorate already-confirmed usage. This entry point never scans a tool directory/database
    /// or refreshes a network account; it remains usable while an initialization scan is stopped.
    public func decorateWithCachedCredits(
        _ detail: ProviderDetail,
        ledgerDetails: [FileDetailRecord],
        window: TimeWindow,
        weekStartMonday: Bool = true,
        now: Date = Date()
    ) async throws -> ProviderDetail {
        try ScanContext.checkCancellation()
        guard detail.providerId == "qwen-work", detail.windowId == window.id else {
            throw ScanFailure.unsupportedFormat
        }
        try loadCreditContexts()
        let history = try await billingStore.cachedHistoryForDetail()
        try ScanContext.checkCancellation()
        var contexts = creditContexts
        // Historical positive-token requests remain useful even if their source files are gone,
        // or before a new-format context cache has ever been written.
        for record in ledgerDetails where record.provider == "qwen-work" && !record.sessionId.isEmpty {
            try ScanContext.checkCancellation()
            let at = record.lastActivity
            guard at != .distantPast else { continue }
            var value = contexts[record.sessionId] ?? CreditSessionContext(
                first: at, last: at, title: record.title, lastActivity: at)
            value.first = min(value.first, at)
            value.last = max(value.last, at)
            if at >= value.lastActivity, !record.title.isEmpty { value.title = record.title }
            value.lastActivity = max(value.lastActivity, at)
            contexts[record.sessionId] = value
        }
        let inWindow = DailyAggregator.windowPredicate(window, weekStartMonday: weekStartMonday, now: now)
        let windowLedger = try history.ledger.filter {
            try ScanContext.checkCancellation()
            return inWindow(DailyAggregator.dateString(for: $0.occurredAt))
        }
        let credits = try Self.matchCreditsToSessions(windowLedger,
            spans: contexts.mapValues { (first: $0.first, last: $0.last) },
            checkCancellation: ScanContext.checkCancellation)
        var totalCredits = 0.0
        for entry in windowLedger {
            try ScanContext.checkCancellation()
            totalCredits += entry.credits
        }
        var seen = Set<String>()
        var sessions = try detail.sessions.map { session in
            try ScanContext.checkCancellation()
            seen.insert(session.sessionId)
            return SessionDetailRecord(sessionId: session.sessionId, title: session.title,
                subtitle: session.subtitle, lastActivity: session.lastActivity,
                tokens: session.tokens, cost: credits[session.sessionId] ?? 0,
                credits: session.credits, models: session.models)
        }
        // A request made before token recording was enabled can still have real billed credits.
        for (sessionId, amount) in credits where !seen.contains(sessionId) {
            try ScanContext.checkCancellation()
            let context = contexts[sessionId]
            sessions.append(SessionDetailRecord(sessionId: sessionId,
                title: context.map { $0.title.isEmpty ? "(无标题会话)" : $0.title } ?? "(无标题会话)",
                subtitle: SessionShortID.make(sessionId), lastActivity: context?.lastActivity ?? .distantPast,
                tokens: TokenBreakdown(), cost: amount))
        }
        sessions.sort { ($0.tokens.total, $0.cost) > ($1.tokens.total, $1.cost) }
        try ScanContext.checkCancellation()
        return ProviderDetail(providerId: detail.providerId, windowId: detail.windowId,
            tokens: detail.tokens, cost: totalCredits, costAvailable: history.isAvailable,
            costSyncedAt: history.lastSyncAt, sources: detail.sources,
            models: detail.models, sessions: sessions, credits: detail.credits)
    }

    /// Called only by the successful main refresh, after its token records are confirmed.
    /// Zero-token events extend the matching window without manufacturing any token record.
    func confirmCreditContext(events: [QwenWorkUsageEvent], details: [FileDetailRecord]) throws {
        try ScanContext.checkCancellation()
        guard events.count == details.count else { throw ScanFailure.unsupportedFormat }
        // An absent source has nothing to confirm. Do not probe or create auxiliary state,
        // especially on a new installation whose state directory is not writable yet.
        guard !events.isEmpty else { return }
        try loadCreditContexts()
        var updated = creditContexts
        for (event, detail) in zip(events, details) {
            try ScanContext.checkCancellation()
            guard event.sessionId == detail.sessionId else { throw ScanFailure.unsupportedFormat }
            var value = updated[event.sessionId] ?? CreditSessionContext(
                first: event.timestamp, last: event.timestamp,
                title: detail.title, lastActivity: detail.lastActivity)
            value.first = min(value.first, event.timestamp)
            value.last = max(value.last, event.timestamp)
            if detail.lastActivity >= value.lastActivity, !detail.title.isEmpty { value.title = detail.title }
            value.lastActivity = max(value.lastActivity, detail.lastActivity)
            updated[event.sessionId] = value
        }
        guard updated != creditContexts else { return }
        if let creditContextURL {
            do {
                ScanContext.current?.setStage(.saving)
                let data = try JSONEncoder().encode(CreditContextFile(version: 1, sessions: updated))
                try ScanContext.checkCancellation()
                try FileManager.default.createDirectory(at: creditContextURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try data.write(to: creditContextURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: creditContextURL.path)
            } catch {
                let failure = ScanFailure.classify(error) == .cancelled ? ScanFailure.cancelled : .saveFailed
                ScanContext.current?.recordFailure(failure)
                throw failure
            }
        }
        creditContexts = updated
    }

    private func loadCreditContexts() throws {
        try ScanContext.checkCancellation()
        guard !creditContextsLoaded else { return }
        guard let creditContextURL else { creditContextsLoaded = true; return }
        do {
            guard try UsageSQLite.sourceExists(path: creditContextURL.path) else {
                creditContextsLoaded = true
                return
            }
            let snapshot = try ScanFileSnapshot.capture(at: creditContextURL)
            let data = try Data(contentsOf: creditContextURL)
            try ScanContext.checkCancellation()
            let file = try JSONDecoder().decode(CreditContextFile.self, from: data)
            guard file.version == 1 else { throw ScanFailure.cacheIncompatible }
            try snapshot.verifyUnchanged(at: creditContextURL)
            try ScanContext.checkCancellation()
            creditContexts = file.sessions
            creditContextsLoaded = true
        } catch {
            let failure = error is DecodingError ? ScanFailure.cacheUnreadable : ScanFailure.classify(error)
            ScanContext.current?.recordFailure(failure)
            throw failure
        }
    }

    public func detail(
        window: TimeWindow,
        weekStartMonday: Bool = true,
        now: Date = Date()
    ) async throws -> ProviderDetail {
        let events = try await QwenWorkEventStore.shared.events(under: sessionsRoot)
        let creditHistory = await billingStore.cachedHistory()
        let metas = try titleMetas()
        return Self.compose(
            events: events,
            // 网页线不可用（精确模式关 / 令牌过期）时**照样显示缓存的流水**，但 costAvailable=false + costSyncedAt
            // 让 Hero 标「截至 HH:mm」——信息不丢、也不会被当成实时数（2026-09-12 用户拍板 1a）
            creditLedger: creditHistory.ledger,
            creditsAvailable: creditHistory.isAvailable,
            creditsSyncedAt: creditHistory.lastSyncAt,
            metas: metas,
            window: window,
            weekStartMonday: weekStartMonday,
            now: now
        )
    }

    /// 全量 **token 明细** → 写进持久账本（v0.3.33）。
    ///
    /// ⚠️ **不含积分**：千问办公的积分来自联网账单（`/user/billings`）+ 与本地会话按时间区间匹配，
    /// 不是逐条日志自带的数（详见 `QwenWorkBillingStore`）。积分保持原链路实时算，
    /// 账本只存 token —— 否则账单一变（同一会话的账单行金额会原地增长），账本里就是陈旧值。
    public func allDetails() async throws -> [FileDetailRecord] {
        let events = try await QwenWorkEventStore.shared.events(under: sessionsRoot)
        return try detailRecords(for: events.filter { $0.tokens.total > 0 })
    }

    /// 给定请求事件逐条出明细，**与入参顺序一一对应**（v0.3.41）。
    /// 主行把每个请求的明细和主列表数存进同一条账本记录，千问办公清理旧日志后明细也还在。
    func detailRecords(for events: [QwenWorkUsageEvent]) throws -> [FileDetailRecord] {
        let metas = try titleMetas()
        return try events.map { e in
            try ScanContext.checkCancellation()
            return FileDetailRecord(provider: "qwen-work", date: e.date, sessionId: e.sessionId,
                             title: metas[e.sessionId]?.resolvedTitle ?? "",
                             model: e.model, lastActivity: e.timestamp, tokens: e.tokens,
                             timing: e.timing)
        }
    }

    public func invalidate() async {
        await QwenWorkEventStore.shared.invalidate()
        transcriptCache.removeAll()
        databaseCache = nil
    }

    static func compose(
        events: [QwenWorkUsageEvent],
        creditLedger: [QwenWorkCreditLedgerEntry],
        creditsAvailable: Bool = true,
        creditsSyncedAt: Date? = nil,
        metas: [String: QwenWorkSessionMeta],
        window: TimeWindow,
        weekStartMonday: Bool,
        now: Date
    ) -> ProviderDetail {
        let inWindow = DailyAggregator.windowPredicate(
            window, weekStartMonday: weekStartMonday, now: now
        )

        var total = TokenBreakdown()
        var totalCredits = 0.0
        var byModel: [String: TokenBreakdown] = [:]
        var bySession: [String: (tokens: TokenBreakdown, last: Date)] = [:]
        /// 会话时间区间，用来把账单行按时间挂回会话（见 `matchCreditsToSessions`）
        var sessionSpan: [String: (first: Date, last: Date)] = [:]

        // token 统计只算真的记到了量的事件；0-token 事件（gate 开启前）只用于算会话区间。
        for event in events where inWindow(event.date) && event.tokens.total > 0 {
            total.add(event.tokens)
            byModel[event.model, default: TokenBreakdown()].add(event.tokens)
            var session = bySession[event.sessionId] ?? (TokenBreakdown(), event.timestamp)
            session.tokens.add(event.tokens)
            session.last = max(session.last, event.timestamp)
            bySession[event.sessionId] = session
        }
        // 区间用**全量**事件算、不受周期过滤影响：跨周期的会话也要能接住落在本周期内的账单行。
        for event in events {
            var span = sessionSpan[event.sessionId] ?? (event.timestamp, event.timestamp)
            span.first = min(span.first, event.timestamp)
            span.last = max(span.last, event.timestamp)
            sessionSpan[event.sessionId] = span
        }

        // 流水来自服务端真实扣减行的差分，且**已只含 `type == 对话`**（见 `QwenWorkBillingRecord`）。
        let windowLedger = creditLedger.filter {
            inWindow(DailyAggregator.dateString(for: $0.occurredAt))
        }
        for entry in windowLedger { totalCredits += entry.credits }
        let creditsBySession = matchCreditsToSessions(windowLedger, spans: sessionSpan, checkCancellation: {})

        // qwork-ultimate 等是套餐/路由别名，不是真实模型 id，无法诚实折算 API 价格。
        // ⚠️ 模型级积分**永远给 0**：账单没有 model 字段，按 token 占比分摊就是编造（spec §1d）。
        let models = byModel.map {
            ModelDetailRecord(modelId: $0.key, tokens: $0.value, cost: 0)
        }.sorted { $0.tokens.total > $1.tokens.total }

        // ⚠️ 会话集合取 token 与积分的**并集**：gate 开启前的会话 token 为 0 却真花了积分，
        // 只按 token 列会话的话，那笔钱就凭空消失 → Hero 总额和「按会话」之和对不上（0804 踩过）。
        let sessionIds = Set(bySession.keys).union(creditsBySession.keys)
        let sessions = sessionIds.map { sessionId -> SessionDetailRecord in
            let meta = metas[sessionId]
            let value = bySession[sessionId]
            return SessionDetailRecord(
                sessionId: sessionId,
                title: meta?.resolvedTitle ?? "(无标题会话)",
                subtitle: SessionShortID.make(sessionId),
                lastActivity: max(value?.last ?? .distantPast, meta?.lastActivity ?? .distantPast),
                tokens: value?.tokens ?? TokenBreakdown(),
                cost: creditsBySession[sessionId] ?? 0
            )
        }.sorted {
            // token 相同（如都是 0）时按积分降序，别让「只有积分」的会话随机排
            $0.tokens.total != $1.tokens.total
                ? $0.tokens.total > $1.tokens.total
                : $0.cost > $1.cost
        }

        return ProviderDetail(
            providerId: "qwen-work",
            windowId: window.id,
            tokens: total,
            cost: totalCredits,
            costAvailable: creditsAvailable,
            costSyncedAt: creditsSyncedAt,
            models: models,
            sessions: sessions
        )
    }

    // MARK: - 积分归因到会话（时间匹配）

    /// 把账单流水挂回本地会话。
    ///
    /// **为什么只能按时间匹配**：本地日志有 session_id（目录名），但服务端账单行**一个 ID 都没有**
    /// ——字段只有 amount / created_at / detail.title / granularity / source / type。
    /// 佐证：官方「已使用」页的详情列全是「桌面端任务」，官方自己也拿不出会话名。
    /// 两边没有公共键，只能拿时间对。详见 spec §1d。
    ///
    /// 匹配规则（顺序即优先级）：
    /// 1. 账单时间落在某会话的 `[首个请求, 末个请求]` 区间内 → 归它；
    /// 2. 否则取最近邻，且间隔 ≤ `matchTolerance`（2 分钟，覆盖"扣费落库晚于末个请求"的常见情况）；
    /// 3. 都不中 → **不归任何会话**。
    ///
    /// ⚠️ 匹配不中的钱**不会消失**：周期总额（Hero 的积分）始终按全部流水算，与本函数无关。
    /// 所以「各会话积分之和 ≤ 周期总额」，差额就是没匹配上的部分——宁可某行不挂，也不要挂错会话。
    static let matchTolerance: TimeInterval = 120

    static func matchCreditsToSessions(
        _ ledger: [QwenWorkCreditLedgerEntry],
        spans: [String: (first: Date, last: Date)]
    ) -> [String: Double] {
        matchCreditsToSessions(ledger, spans: spans, checkCancellation: {})
    }

    static func matchCreditsToSessions(
        _ ledger: [QwenWorkCreditLedgerEntry],
        spans: [String: (first: Date, last: Date)],
        checkCancellation: () throws -> Void
    ) rethrows -> [String: Double] {
        guard !spans.isEmpty else { return [:] }
        var result: [String: Double] = [:]
        for entry in ledger {
            try checkCancellation()
            let at = entry.occurredAt
            // 区间命中优先；同一时刻被多个会话区间覆盖时取区间更短的那个（更"贴身"的会话）
            let containing = try spans
                .filter {
                    try checkCancellation()
                    return $0.value.first <= at && at <= $0.value.last
                }
                .min { lhs, rhs in
                    lhs.value.last.timeIntervalSince(lhs.value.first)
                        < rhs.value.last.timeIntervalSince(rhs.value.first)
                }
            if let hit = containing {
                result[hit.key, default: 0] += entry.credits
                continue
            }
            let nearest = try spans
                .map {
                    try checkCancellation()
                    return ($0.key, min(abs($0.value.first.timeIntervalSince(at)),
                                        abs($0.value.last.timeIntervalSince(at))))
                }
                .min { $0.1 < $1.1 }
            if let nearest, nearest.1 <= matchTolerance {
                result[nearest.0, default: 0] += entry.credits
            }
        }
        return result
    }

    // MARK: - 会话标题

    /// 会话标题只是附加信息：读不了就沿用上次读到的（没有就先空着），记一条提醒，用量照常入账。
    /// 0.3.49 验收前的版本让标题读不了拖垮整个千问办公的读取（10-16 实测：千问办公没开时 agents.db 打不开）。
    private func titleMetas() throws -> [String: QwenWorkSessionMeta] {
        var metas: [String: QwenWorkSessionMeta]
        do { metas = try loadTranscriptMetas() }
        catch {
            try ScanContext.skipUnreadableFile(error)
            metas = Self.merged(transcriptCache.values.map(\.metas))
        }
        let database: [String: QwenWorkSessionMeta]
        do { database = try loadDatabaseMetas() }
        catch {
            try ScanContext.skipUnreadableFile(error)
            database = databaseCache?.metas ?? [:]
        }
        for (sessionId, databaseMeta) in database {
            try ScanContext.checkCancellation()
            if var current = metas[sessionId] {
                current.merge(databaseMeta)
                metas[sessionId] = current
            } else {
                metas[sessionId] = databaseMeta
            }
        }
        return metas
    }

    private static func merged(_ parts: [[String: QwenWorkSessionMeta]]) -> [String: QwenWorkSessionMeta] {
        var result: [String: QwenWorkSessionMeta] = [:]
        for part in parts {
            for (sessionId, meta) in part {
                if var current = result[sessionId] {
                    current.merge(meta)
                    result[sessionId] = current
                } else {
                    result[sessionId] = meta
                }
            }
        }
        return result
    }

    // MARK: - 会话标题：transcript fallback

    private func loadTranscriptMetas() throws -> [String: QwenWorkSessionMeta] {
        let files = try JSONLReader.findFiles(under: projectsRoot) { $0.pathExtension == "jsonl" }
        var result: [String: QwenWorkSessionMeta] = [:]

        for url in files {
            try ScanContext.checkCancellation()
            let path = url.path
            // 一个文件读不了：用它上次的标题，别的文件照常读
            let parsed: [String: QwenWorkSessionMeta]
            do { parsed = try transcriptMeta(url: url) }
            catch {
                try ScanContext.skipUnreadableFile(error)
                parsed = transcriptCache[path]?.metas ?? [:]
            }

            for (sessionId, meta) in parsed {
                if var current = result[sessionId] {
                    current.merge(meta)
                    result[sessionId] = current
                } else {
                    result[sessionId] = meta
                }
            }
        }
        return result
    }

    private func transcriptMeta(url: URL) throws -> [String: QwenWorkSessionMeta] {
        let path = url.path
        let fileMeta = try ScanFileSnapshot.capture(at: url)
        if let cached = transcriptCache[path],
           cached.mtime == fileMeta.mtime, cached.size == fileMeta.size {
            ScanContext.current?.cacheHit()
            return cached.metas
        }
        if let saved = try checkpoints.load(kind: "qwen-transcript-meta", source: url,
                                            snapshot: fileMeta, version: 1,
                                            as: [String: QwenWorkSessionMeta].self) {
            transcriptCache[path] = MetaCacheEntry(mtime: fileMeta.mtime, size: fileMeta.size, metas: saved)
            return saved
        }
        let parsed = try Self.parseTranscriptMeta(url: url)
        try checkpoints.save(parsed, kind: "qwen-transcript-meta", source: url,
                             snapshot: fileMeta, version: 1)
        transcriptCache[path] = MetaCacheEntry(mtime: fileMeta.mtime, size: fileMeta.size, metas: parsed)
        return parsed
    }

    static func parseTranscriptMeta(url: URL) throws -> [String: QwenWorkSessionMeta] {
        var metas: [String: QwenWorkSessionMeta] = [:]
        try JSONLReader.forEachLine(at: url) { obj in
            guard let sessionId = (obj["sessionId"] as? String)
                    ?? (obj["session_id"] as? String),
                  !sessionId.isEmpty
            else { return }

            let timestamp = (obj["timestamp"] as? String).flatMap(ISODateParser.parse)
            var meta = metas[sessionId] ?? QwenWorkSessionMeta()
            if let timestamp { meta.lastActivity = max(meta.lastActivity, timestamp) }
            if meta.cwd == nil { meta.cwd = obj["cwd"] as? String }

            switch obj["type"] as? String {
            case "custom-title":
                if let title = nonEmpty(obj["customTitle"] as? String) {
                    meta.customTitle = title
                }
            case "ai-title":
                if let title = nonEmpty(obj["aiTitle"] as? String) {
                    meta.aiTitle = title
                }
            case "user":
                if meta.firstUserText == nil,
                   (obj["isMeta"] as? Bool) != true,
                   (obj["isSidechain"] as? Bool) != true,
                   let message = obj["message"] as? [String: Any] {
                    meta.firstUserText = plainUserText(message["content"])
                }
            default:
                break
            }
            metas[sessionId] = meta
        }
        return metas
    }

    private static func plainUserText(_ content: Any?) -> String? {
        func clean(_ value: String) -> String? {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("<") else { return nil }
            return String(text.prefix(80))
        }

        if let value = content as? String { return clean(value) }
        if let parts = content as? [[String: Any]] {
            for part in parts where (part["type"] as? String) == "text" {
                if let value = part["text"] as? String, let text = clean(value) {
                    return text
                }
            }
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - 会话标题：agents.db（侧栏真实标题，最高优先级）

    private func loadDatabaseMetas() throws -> [String: QwenWorkSessionMeta] {
        try ScanContext.checkCancellation()
        guard let databasePath, try UsageSQLite.sourceExists(path: databasePath) else { return [:] }
        let meta = try UsageSQLite.Snapshot.capture(path: databasePath)
        if let cached = databaseCache,
           cached.mtime == meta.mtime, cached.size == meta.size {
            return cached.metas
        }
        let parsed = try Self.queryDatabaseMetas(path: databasePath)
        databaseCache = MetaCacheEntry(mtime: meta.mtime, size: meta.size, metas: parsed)
        return parsed
    }

    static func queryDatabaseMetas(path: String) throws -> [String: QwenWorkSessionMeta] {
        try UsageSQLite.read(path: path) { database in
        let sql = """
        SELECT s.session_id,
               COALESCE(NULLIF(s.name, ''), NULLIF(c.name, '')),
               s.updated_at
          FROM sub_chats AS s
          LEFT JOIN chats AS c ON c.id = s.chat_id
         WHERE s.session_id IS NOT NULL
           AND s.session_id != ''
        """
        let statement = try UsageSQLite.prepare(sql, database: database)
        defer { sqlite3_finalize(statement) }

        var result: [String: QwenWorkSessionMeta] = [:]
        while try UsageSQLite.next(statement) {
            guard let sessionChars = sqlite3_column_text(statement, 0) else { continue }
            let sessionId = String(cString: sessionChars)
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) }
            let rawTimestamp = sqlite3_column_int64(statement, 2)
            let seconds = rawTimestamp > 10_000_000_000
                ? Double(rawTimestamp) / 1000.0
                : Double(rawTimestamp)
            result[sessionId] = QwenWorkSessionMeta(
                databaseTitle: nonEmpty(title),
                lastActivity: seconds > 0
                    ? Date(timeIntervalSince1970: seconds)
                    : .distantPast
            )
        }
        return result
        }
    }
}
