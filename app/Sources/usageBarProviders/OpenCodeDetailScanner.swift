import Foundation
import usageBarCore

/// OpenCode 明细页扫描器：消息级归因 + subagent 收敛。
///
/// 与 `OpenCodeProvider` 共用 `OpenCodeDB` 读库；窗口过滤用消息自己的日界串，
/// 保证明细合计与主行完全对得上（同一套 `DailyAggregator.windowPredicate` 口径）。
public actor OpenCodeDetailScanner {
    public static let shared = OpenCodeDetailScanner()
    public init() {}

    private struct CacheSnapshot {
        let snapshot: UsageSQLite.Snapshot
        let messages: [OpenCodeDB.MessageRow]
        let sessions: [String: OpenCodeDB.SessionInfo]
    }

    private var cache: CacheSnapshot?

    public func detail(window: TimeWindow, weekStartMonday: Bool = true,
                       now: Date = Date()) async throws -> ProviderDetail {
        let (messages, sessions) = try loadAll()
        return Self.compose(messages: messages, sessions: sessions,
                            window: window, weekStartMonday: weekStartMonday, now: now)
    }

    /// 全量明细 → 写进持久账本（v0.3.33）。
    /// ⚠️ subagent 子会话仍收敛到根会话（与 `compose` 同口径），否则详情页会话数对不上。
    public func allDetails() async throws -> [FileDetailRecord] {
        let (messages, sessions) = try loadAll()
        return try messages.map { m in
            try ScanContext.checkCancellation()
            let root = OpenCodeDB.rootSessionId(of: m.sessionId, in: sessions)
            var timing = GenerationTiming()
            timing.add(output: m.tokens.output, millis: m.genMillis)   // output 已含思考，与计入口径一致
            return FileDetailRecord(provider: "opencode", date: m.date, sessionId: root,
                                    title: sessions[root]?.title ?? "",
                                    model: m.modelId, lastActivity: m.time, tokens: m.tokens,
                                    timing: timing)
        }
    }

    /// 纯聚合逻辑（静态、无 IO，单测直接打）
    static func compose(messages: [OpenCodeDB.MessageRow],
                        sessions: [String: OpenCodeDB.SessionInfo],
                        window: TimeWindow, weekStartMonday: Bool, now: Date) -> ProviderDetail {
        let inWindow = DailyAggregator.windowPredicate(window, weekStartMonday: weekStartMonday, now: now)
        let filtered = messages.filter { inWindow($0.date) }

        var totalTokens = TokenBreakdown()
        var totalCost = 0.0
        var bySession: [String: (tokens: TokenBreakdown, cost: Double, lastActivity: Date)] = [:]
        var byModel: [String: (tokens: TokenBreakdown, cost: Double)] = [:]

        for m in filtered {
            totalTokens.add(m.tokens)
            totalCost += m.cost

            // subagent 子会话收敛到根会话
            let root = OpenCodeDB.rootSessionId(of: m.sessionId, in: sessions)
            if var s = bySession[root] {
                s.tokens.add(m.tokens)
                s.cost += m.cost
                s.lastActivity = max(s.lastActivity, m.time)
                bySession[root] = s
            } else {
                bySession[root] = (m.tokens, m.cost, m.time)
            }

            if var mo = byModel[m.modelId] {
                mo.tokens.add(m.tokens)
                mo.cost += m.cost
                byModel[m.modelId] = mo
            } else {
                byModel[m.modelId] = (m.tokens, m.cost)
            }
        }

        let sessionRecords = bySession.map { sid, val in
            let title = sessions[sid]?.title ?? ""
            return SessionDetailRecord(
                sessionId: sid,
                title: title.isEmpty ? String(sid.prefix(12)) : title,
                subtitle: String(sid.prefix(8)),
                lastActivity: val.lastActivity,
                tokens: val.tokens,
                cost: val.cost
            )
        }.sorted { $0.tokens.total > $1.tokens.total }

        let modelRecords = byModel.map { mid, val in
            ModelDetailRecord(
                modelId: mid,
                tokens: val.tokens,
                cost: val.cost
            )
        }.sorted { $0.tokens.total > $1.tokens.total }

        return ProviderDetail(
            providerId: "opencode",
            windowId: window.id,
            tokens: totalTokens,
            cost: totalCost,
            models: modelRecords,
            sessions: sessionRecords
        )
    }

    private func loadAll() throws -> (messages: [OpenCodeDB.MessageRow], sessions: [String: OpenCodeDB.SessionInfo]) {
        try ScanContext.checkCancellation()
        let path = OpenCodeDB.dbPath
        guard try UsageSQLite.sourceExists(path: path) else { return ([], [:]) }
        let meta = try UsageSQLite.Snapshot.capture(path: path)

        if let c = cache, c.snapshot == meta {
            return (c.messages, c.sessions)
        }

        let (messages, sessions) = try OpenCodeDB.load(dbPath: path)
        try meta.verifyUnchanged(path: path)
        cache = CacheSnapshot(snapshot: meta, messages: messages, sessions: sessions)
        return (messages, sessions)
    }

}
