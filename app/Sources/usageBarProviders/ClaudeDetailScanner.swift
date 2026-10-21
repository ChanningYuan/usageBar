import Foundation
import usageBarCore

/// Claude 详情懒加载扫描器（drill-in 展开分会话 / 分模型时才跑，独立于主刷新快路径）。
///
/// 复用 `~/.claude/projects/*/*.jsonl`（含 subagents/），按 (source, sessionId, model, date)
/// 聚合 5 列 token，并解析 ai-title / 首条用户输入 / cwd 作为会话标题。
///
/// 带独立的「按文件 mtime 内存缓存」：窗口切换只做便宜的重聚合、不重解析；数据变了调 `invalidate()`。
/// 与主行完全同源、同去重口径（message.id 文件内去重）；主行统一归 `claude-code`，
/// 详情再按官方直连 / 中转代理两类来源解释构成。
public actor ClaudeDetailScanner {
    public static let shared = ClaudeDetailScanner()
    public init() {}

    // MARK: - 缓存单元（窗口无关，按文件缓存）

    fileprivate struct Unit {
        let source: ClaudeSource
        let sessionId: String
        let model: String
        let date: String
        var tokens: TokenBreakdown
        /// 输出速度分量（v0.3.47）。按新口径解析的恒非 nil（可能为 0），见 `FileDetailRecord.timedOutput`
        var timing = GenerationTiming()
    }

    fileprivate struct SessionMeta {
        var customTitle: String? = nil
        var aiTitle: String?
        var firstUserText: String?
        var cwd: String?
        var lastActivity: Date
    }

    fileprivate struct FileParse {
        let units: [Unit]
        let metas: [String: SessionMeta]
        /// 该文件里出现过的全部上游 `message.usage.request_id`（Qoder CLI 跨源去重用）
        let requestIds: Set<String>
    }

    /// 单个 transcript 的**会话索引**——只有标题和请求 ID，不含任何 token 数据。
    ///
    /// 给「只要标题 / 只要请求 ID」的调用方用（当前是 Qoder CLI）。存在的理由见 `index(url:)`。
    public struct TranscriptIndex: Sendable, Codable {
        /// sessionId → 已按优先级解析好的会话标题（解析不出标题的会话不入表）
        public let titles: [String: String]
        /// 该文件用到的全部上游 request_id。
        /// Claude 官方 transcript **没有**这个字段（本机 6,555 条实测全无），只有 Qoder 的 fork 版会写。
        public let requestIds: Set<String>
    }

    private struct CacheEntry {
        let mtime: Date
        let size: Int
        let parse: FileParse
    }

    private var cache: [String: CacheEntry] = [:]

    // MARK: - 对外入口

    /// 扫描并聚合某个 Claude 同构 transcript 源在某窗口的明细。
    ///
    /// ⚠️ 文件源必须由调用方传入（v0.3.22 起）。此前这里的路径是**写死**的 `~/.claude/projects`、
    /// 完全无视传进来的 `providerId` —— Cowork 等同构 provider 一旦放开 drill-in，就会把
    /// **Claude Code 的数据当成自己的显示**。当时只是被 `UsageView` 的手写白名单恰好挡住，bug 未暴露。
    /// 现在文件源随 provider 声明表（`ProviderDetailSpec.scanner`）下发，同源不同根，互不串。
    ///
    /// `includeHidden` / `requirePath` / `excludePath` 必须与对应 provider 的**主行扫描口径逐字一致**，
    /// 否则详情页的分项之和会对不上列表主行。
    public func detail(providerId: String, root: URL,
                       includeHidden: Bool = false,
                       requirePath: String? = nil,
                       excludePath: String? = nil,
                       window: TimeWindow,
                       weekStartMonday: Bool = true, now: Date = Date()) async throws -> ProviderDetail {
        try ScanContext.checkCancellation()
        var units: [Unit] = []
        var metas: [String: SessionMeta] = [:]

        for url in try allFiles(root: root, includeHidden: includeHidden,
                            requirePath: requirePath, excludePath: excludePath) {
            try ScanContext.checkCancellation()
            let path = url.path
            let meta = try ScanFileSnapshot.capture(at: url)

            let fp: FileParse
            if let c = cache[path], c.mtime == meta.mtime, c.size == meta.size {
                fp = c.parse
            } else {
                fp = try parse(url: url)
                try meta.verifyUnchanged(at: url)
                cache[path] = CacheEntry(mtime: meta.mtime, size: meta.size, parse: fp)
            }

            units.append(contentsOf: fp.units)
            for (sid, m) in fp.metas {
                if var existing = metas[sid] {
                    existing.customTitle = m.customTitle ?? existing.customTitle
                    existing.aiTitle = m.aiTitle ?? existing.aiTitle
                    existing.firstUserText = existing.firstUserText ?? m.firstUserText
                    existing.cwd = existing.cwd ?? m.cwd
                    existing.lastActivity = max(existing.lastActivity, m.lastActivity)
                    metas[sid] = existing
                } else {
                    metas[sid] = m
                }
            }
        }

        return aggregate(providerId: providerId, window: window,
                         weekStartMonday: weekStartMonday, now: now,
                         units: units, metas: metas)
    }

    /// 数据可能已变（主刷新后）→ 清缓存，下次重扫。
    public func invalidate() { cache.removeAll() }

    /// 解析单个 transcript，产出**写进持久账本的明细条目**（v0.3.33 起）。
    ///
    /// 由各 provider 在**主扫盘**时调用：同一次文件解析既算主行总量、又落明细，
    /// 详情页此后从账本读，不再重扫源文件（根治 issue #8 的列表/详情分叉）。
    ///
    /// `attachSource`：Claude Code 才需要区分官方直连 / 中转代理（详情页「按来源」区）。
    /// 其余复用本解析器的 provider（Cowork / Qoder CLI）传 false，`source` 存 nil。
    nonisolated public static func detailRecords(url: URL, providerId: String,
                                                 attachSource: Bool) throws -> [FileDetailRecord] {
        let fp = try parseTranscript(url: url)
        return try fp.units.map { u in
            try ScanContext.checkCancellation()
            let m = fp.metas[u.sessionId]
            return FileDetailRecord(
                provider: providerId, date: u.date, sessionId: u.sessionId,
                title: resolvedTitle(m), model: u.model,
                lastActivity: m?.lastActivity ?? .distantPast,
                tokens: u.tokens,
                source: attachSource ? u.source.rawValue : nil,
                timing: u.timing)
        }
    }

    /// 由明细汇总出主列表的按日记录（v0.3.41）：主列表与明细来自同一次解析，按构造就不可能对不上。
    /// token = 明细五列之和（输入 + 输出 + 缓存写 5m + 缓存写 1h + 缓存读），浅色段 = 缓存读。
    nonisolated public static func dailyRecords(from details: [FileDetailRecord],
                                                provider: String) -> [FileDailyRecord] {
        var totals: [String: Int] = [:]
        var cached: [String: Int] = [:]
        for d in details where d.provider == provider {
            totals[d.date, default: 0] += d.tokens.total
            cached[d.date, default: 0] += d.cacheRead
        }
        return totals.keys.sorted().compactMap { date in
            guard let token = totals[date], token > 0 else { return nil }
            return FileDailyRecord(provider: provider, date: date, token: token, cachedToken: cached[date] ?? 0)
        }
    }

    /// 解析单个 transcript 的**会话索引**（标题 + 请求 ID），一趟读完，不产出 token 数据。
    ///
    /// ## 为什么不能用 `detailRecords` 代替（GitHub issue #10 的根）
    ///
    /// `detailRecords` 是 `fp.units.map { … }`——**usage 全 0 的 transcript 产出 0 条记录，
    /// 会话标题随之一起丢掉**。Qoder CLI 恰恰是这种情况：没开 `QODER_EXPOSE_TOKEN_USAGE` 时
    /// transcript 里 usage 全是 0，而它的 token 真值在 segments 里。于是「Qoder 自己
    /// Chat Sessions 明明有标题、usageBar 却一律显示 (无标题会话)」。标题必须走这条独立出口取。
    ///
    /// ## 为什么和 request_id 合并成一个出口
    ///
    /// Qoder CLI 每轮刷新都要完整读一遍 `~/.qoder/projects/**`（跨源去重要收集 request_id，
    /// 这一步在 mtime 缓存 lookup **之前**、不受缓存保护）。标题若另开一趟就是**每轮多读一遍全部
    /// transcript**。合成一个出口 = 读盘趟数不变。
    ///
    /// ⚠️ `requestIds` 的收集时机刻意放在所有 token 判据**之前**，与 v0.3.33 的
    /// `QoderCliProvider.requestIds(in:)` 口径逐字一致——合并解析趟数不允许顺手改动 token 数字。
    nonisolated public static func index(url: URL) throws -> TranscriptIndex {
        let fp = try parseTranscript(url: url)
        return TranscriptIndex(
            titles: try fp.metas.compactMapValues { meta in
                try ScanContext.checkCancellation()
                let t = resolvedTitle(meta)
                return t.isEmpty ? nil : t
            },
            requestIds: fp.requestIds)
    }

    /// 会话标题的**唯一**判定处：自定义改名 > AI 标题 > 首条用户输入 > cwd 末级名。
    ///
    /// 与 Qoder Agent SDK `SDKSessionInfo.summary` 的 `customTitle || aiTitle || firstPrompt`
    /// 逐级对应——usageBar 不另发明一套标题算法，否则会和 Qoder / Claude 自己的会话列表对不上。
    /// `detailRecords` 和 `index` 共用它，两个出口不会漂移。
    fileprivate static func resolvedTitle(_ m: SessionMeta?) -> String {
        m?.customTitle
            ?? m?.aiTitle
            ?? m?.firstUserText
            ?? m?.cwd.map { ($0 as NSString).lastPathComponent }
            ?? ""
    }

    // MARK: - 文件枚举（与 ClaudeJsonlScanner 同源）

    /// 列出该源下的所有 transcript。源由调用方给（见 `detail(providerId:root:...)` 的说明）。
    private func allFiles(root: URL, includeHidden: Bool,
                          requirePath: String?, excludePath: String?) throws -> [URL] {
        return try JSONLReader.findFiles(under: root, includeHidden: includeHidden) { url in
            guard url.pathExtension == "jsonl" else { return false }
            if let req = requirePath, !url.path.contains(req) { return false }
            if let exc = excludePath, url.path.contains(exc) { return false }
            return true
        }
    }

    // MARK: - 单文件解析（窗口无关）

    private func parse(url: URL) throws -> FileParse { try Self.parseTranscript(url: url) }

    /// 纯解析（无状态，可从 actor 外调用）。实例方法 `parse` 与账本入口 `detailRecords` 共用它，
    /// 保证「主扫盘写账本」和「详情页兜底重扫」两条路径逐字同口径。
    nonisolated fileprivate static func parseTranscript(url: URL) throws -> FileParse {
        try ScanContext.checkCancellation()
        var acc: [String: Unit] = [:]          // key = source|session|model|date
        var metas: [String: SessionMeta] = [:]
        var seenIds = Set<String>()
        var requestIds = Set<String>()

        // ── 输出速度（v0.3.47）：一条回复 = 同一 message.id 的若干行（每个内容块写完落一行）。
        // 开始 = 这条回复**第一次出现之前**紧邻那一行的时间（用户消息 / 工具结果写入的时刻 = 请求发出）；
        // 结束 = 这条回复**最后一行**的时间；输出 = 各行 output_tokens 的最大值（= 最终值）。
        // ⚠️ 三个实测的坑：
        //   - Qoder CLI 的 fork 先写一行**不带 usage** 的同 id 行、再写带 usage 的，两行同一时刻 → 「第一次出现」
        //     必须把不带 usage 的行也算上，否则开始 = 自己的前一行，耗时恒 0、整个来源没有速度；
        //   - 旧版客户端（Cowork 的 claude-sonnet-4-6 实测 58/197 条）首行 output 是流式中途的临时值（0 / 6），
        //     末行才是最终值 → 速度必须用最大值，用首行会算出 5 tok/s；
        //   - 时间先存原串（Claude 一律写定长 UTC 串），用到才解析，省掉每行一次日期解析。
        var prevLineTs: String? = nil
        var messageStart: [String: String] = [:]       // message.id → 第一次出现之前那一行的时间
        var seenMessageLine = Set<String>()             // 出现过的 message.id（含不带 usage 的行）
        var lastLineOf: [String: String] = [:]          // message.id → 最后一行时间
        var maxOutputOf: [String: Int] = [:]            // message.id → 各行 output_tokens 最大值
        var pendingTiming: [String: String] = [:]       // 计入了 token 的 message.id → 归账 key

        try JSONLReader.forEachLine(at: url) { obj in
            let lineTs = obj["timestamp"] as? String
            let startOfThisLine = prevLineTs
            defer { if let lineTs { prevLineTs = lineTs } }

            let type = obj["type"] as? String
            if type == "assistant", let message = obj["message"] as? [String: Any],
               let mid = message["id"] as? String, !mid.isEmpty {
                if seenMessageLine.insert(mid).inserted, let s = startOfThisLine { messageStart[mid] = s }
                if let lineTs { lastLineOf[mid] = lineTs }
                if let o = (message["usage"] as? [String: Any])?["output_tokens"] as? Int {
                    maxOutputOf[mid] = max(maxOutputOf[mid] ?? 0, o)
                }
            }
            let sid = (obj["sessionId"] as? String) ?? (obj["session_id"] as? String) ?? ""
            guard !sid.isEmpty else { return }

            switch type {
            case "assistant":
                guard let message = obj["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any] else { return }

                // 上游请求 ID（Qoder CLI 跨源去重用）。
                // ⚠️ 收在这里 = 在 message.id 去重、模型过滤、token 归零判据**全部之前**，
                // 与 v0.3.33 那版 `QoderCliProvider.requestIds(in:)` 的口径逐字一致。
                // 往后挪一行都会改变 Qoder CLI 的去重集合，进而悄悄改动它的 token 数字。
                if let rid = usage["request_id"] as? String, !rid.isEmpty { requestIds.insert(rid) }

                guard let tsStr = obj["timestamp"] as? String,
                      let ts = ISODateParser.parse(tsStr) else { return }

                let messageId = (message["id"] as? String) ?? ""
                if !messageId.isEmpty {
                    if seenIds.contains(messageId) { return }
                    seenIds.insert(messageId)
                }

                let model = (message["model"] as? String) ?? ""
                if model.isEmpty || model == "<synthetic>" { return }

                let source = ClaudeSource.classify(messageId: messageId, modelId: model)

                let input = (usage["input_tokens"] as? Int) ?? 0
                let output = (usage["output_tokens"] as? Int) ?? 0
                let cacheRead = (usage["cache_read_input_tokens"] as? Int) ?? 0
                // 缓存写入以 `cache_creation_input_tokens` 总数为准（计费字段、主列表一直用它）；
                // `cache_creation` 里的 5m / 1h 拆分只用来分配比例：1h 取拆分值（不超过总数），其余归 5m。
                // 2026-09-17 实测上游偶有拆分与总数矛盾（claude-opus-4-8：总数 0 而拆分 1h 2,246；
                // 总数 630,881 而拆分 1h 2,125），此前按拆分算明细 → 5 个文件主列表与详情差 1,041,409。
                // 旧 transcript 没有拆分对象 → 1h 为 0、整块归 5m，与原行为一致。
                let cacheCreateTotal = (usage["cache_creation_input_tokens"] as? Int) ?? 0
                var c1 = 0
                if let cc = usage["cache_creation"] as? [String: Any] {
                    c1 = min((cc["ephemeral_1h_input_tokens"] as? Int) ?? 0, cacheCreateTotal)
                }
                let c5 = cacheCreateTotal - c1

                let tb = TokenBreakdown(input: input, output: output,
                                        cacheCreate5m: c5, cacheCreate1h: c1, cacheRead: cacheRead)
                if tb.total == 0 { return }

                let date = DailyAggregator.dateString(for: ts)
                let key = "\(source.rawValue)|\(sid)|\(model)|\(date)"
                if var u = acc[key] {
                    u.tokens.add(tb); acc[key] = u
                } else {
                    acc[key] = Unit(source: source, sessionId: sid, model: model, date: date, tokens: tb)
                }
                if messageId.isEmpty {
                    // 没有 message.id 的回复无法跨行追踪，只能当它只有这一行
                    let start = startOfThisLine.flatMap(ISODateParser.parse)
                    acc[key]?.timing.add(output: output,
                                         millis: start.map { GenerationTiming.millis(from: $0, to: ts) })
                } else {
                    pendingTiming[messageId] = key
                }

                var m = metas[sid] ?? SessionMeta(aiTitle: nil, firstUserText: nil, cwd: nil, lastActivity: ts)
                m.cwd = m.cwd ?? (obj["cwd"] as? String)
                m.lastActivity = max(m.lastActivity, ts)
                metas[sid] = m

            case "ai-title":
                if let t = (obj["aiTitle"] as? String), !t.isEmpty {
                    let ts = (obj["timestamp"] as? String).flatMap(ISODateParser.parse)
                        ?? metas[sid]?.lastActivity ?? .distantPast
                    var m = metas[sid] ?? SessionMeta(aiTitle: nil, firstUserText: nil, cwd: nil, lastActivity: ts)
                    m.aiTitle = t          // 取最后一条（后写覆盖前写）
                    metas[sid] = m
                }

            case "custom-title":
                // 用户 /rename 手动改名（`{"type":"custom-title","customTitle":"...","sessionId":"..."}`，
                // 无 timestamp）。优先级最高——手动命名是用户明确意图，压过 ai-title 自动标题。
                // 同版 rename 还会写一条 `agent-name`，此处不解析它：subagent 场景也用该类型，会误伤。
                if let t = (obj["customTitle"] as? String), !t.isEmpty {
                    let ts = metas[sid]?.lastActivity ?? .distantPast
                    var m = metas[sid] ?? SessionMeta(aiTitle: nil, firstUserText: nil, cwd: nil, lastActivity: ts)
                    m.customTitle = t      // 取最后一条（多次 rename 后写覆盖前写）
                    metas[sid] = m
                }

            case "user":
                if metas[sid]?.firstUserText == nil,
                   (obj["isMeta"] as? Bool) != true,
                   (obj["isSidechain"] as? Bool) != true,
                   let message = obj["message"] as? [String: Any],
                   let text = Self.plainUserText(message["content"]) {
                    let ts = (obj["timestamp"] as? String).flatMap(ISODateParser.parse) ?? .distantPast
                    var m = metas[sid] ?? SessionMeta(aiTitle: nil, firstUserText: nil, cwd: nil, lastActivity: ts)
                    m.firstUserText = text
                    m.cwd = m.cwd ?? (obj["cwd"] as? String)
                    metas[sid] = m
                }

            default:
                break
            }
        }

        for (mid, key) in pendingTiming {
            guard let start = messageStart[mid].flatMap(ISODateParser.parse),
                  let end = lastLineOf[mid].flatMap(ISODateParser.parse) else { continue }
            acc[key]?.timing.add(output: maxOutputOf[mid] ?? 0, millis: GenerationTiming.millis(from: start, to: end))
        }

        return FileParse(units: Array(acc.values), metas: metas, requestIds: requestIds)
    }

    /// 从 user `message.content` 提取可读首句（跳过命令 / caveat / 工具结果块）。
    private static func plainUserText(_ content: Any?) -> String? {
        func clean(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return nil }
            if t.hasPrefix("<") { return nil }   // <command-...> / <local-command...> / caveat 包裹
            return String(t.prefix(80))
        }
        if let s = content as? String { return clean(s) }
        if let arr = content as? [[String: Any]] {
            for part in arr where (part["type"] as? String) == "text" {
                if let s = part["text"] as? String, let c = clean(s) { return c }
            }
        }
        return nil
    }

    // MARK: - 聚合（窗口相关）

    private func aggregate(providerId: String, window: TimeWindow,
                           weekStartMonday: Bool, now: Date,
                           units: [Unit], metas: [String: SessionMeta]) -> ProviderDetail {
        // ⚠️ v0.3.22 修复：这里原先有一道 `guard providerId == "claude-code" else { return .empty(...) }`。
        // 文件源虽然参数化了，但**聚合函数还硬判 providerId** → Cowork / Qoder CLI / Qoder Work
        // 三个复用本扫描器的 provider，详情页点进去**全是空的**（"该周期这个来源没有用量"）。
        // 本扫描器现在是「Claude 同构 transcript」的通用扫描器，不再是 claude-code 专属。
        //
        // `sources`（官方直连 / 中转代理）照常算——展示层由 `spec.hasSources` 决定要不要渲染，
        // 只有 Claude Code 声明了它；其余 provider 算了也不显示，无副作用。
        let inWindow = DailyAggregator.windowPredicate(window, weekStartMonday: weekStartMonday, now: now)

        var hero = TokenBreakdown()
        var heroCost = 0.0
        var bySource: [ClaudeSource: TokenBreakdown] = [:]
        var sourceCost: [ClaudeSource: Double] = [:]
        var byModel: [String: TokenBreakdown] = [:]
        var modelCost: [String: Double] = [:]
        var bySession: [String: TokenBreakdown] = [:]
        var sessionCost: [String: Double] = [:]

        for u in units where inWindow(u.date) {
            let c = UnifiedPricing.cost(u.tokens, modelId: u.model)
            hero.add(u.tokens); heroCost += c
            bySource[u.source, default: TokenBreakdown()].add(u.tokens)
            sourceCost[u.source, default: 0] += c
            byModel[u.model, default: TokenBreakdown()].add(u.tokens)
            modelCost[u.model, default: 0] += c
            bySession[u.sessionId, default: TokenBreakdown()].add(u.tokens)
            sessionCost[u.sessionId, default: 0] += c
        }

        let sources = ClaudeSource.allCases.compactMap { source -> SourceDetailRecord? in
            guard let tb = bySource[source], tb.total > 0 else { return nil }
            return SourceDetailRecord(source: source, tokens: tb, cost: sourceCost[source] ?? 0)
        }

        let models = byModel.map { (mid, tb) in
            ModelDetailRecord(modelId: mid, tokens: tb, cost: modelCost[mid] ?? 0)
        }.sorted { $0.tokens.total > $1.tokens.total }

        let sessions = bySession.map { (sid, tb) -> SessionDetailRecord in
            let m = metas[sid]
            let title = m?.customTitle
                ?? m?.aiTitle
                ?? m?.firstUserText
                ?? m?.cwd.map { ($0 as NSString).lastPathComponent }
                ?? "(无标题会话)"
            return SessionDetailRecord(sessionId: sid, title: title,
                                       subtitle: String(sid.prefix(8)),
                                       lastActivity: m?.lastActivity ?? .distantPast,
                                       tokens: tb, cost: sessionCost[sid] ?? 0)
        }.sorted { $0.tokens.total > $1.tokens.total }

        return ProviderDetail(providerId: providerId, windowId: window.id,
                              tokens: hero, cost: heroCost, sources: sources,
                              models: models, sessions: sessions)
    }
}
