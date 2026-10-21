import Foundation
import usageBarCore

/// 千问办公（QwenWorkCN）单次模型请求的真实 token 记录。
///
/// 来源：`~/.qwenworkcn/logs/sessions/**/segments/*.jsonl` 中的
/// `type == "model.response.completed"` 事件。`turn.finished` 也带 token 汇总，
/// 但它是整轮汇总，和逐请求事件同时相加会重复统计，所以明确忽略。
struct QwenWorkUsageEvent: Sendable, Equatable, Codable {
    let sessionId: String
    let requestId: String
    let timestamp: Date
    let date: String
    let model: String
    let tokens: TokenBreakdown
    /// 从发出请求（`model.request.started`）到回答完（`model.response.completed`）的毫秒数（v0.3.47）。
    /// 按 request_id 在同一个 segment 文件内配对；配不上为 nil。不参与任何 token 计算。
    var genMillis: Int? = nil

    /// 写进账本明细的速度分量（输出用这条请求计入的 output）
    var timing: GenerationTiming {
        var t = GenerationTiming()
        t.add(output: tokens.output, millis: genMillis)
        return t
    }
}

/// 千问办公 segment 的唯一解析口径。
///
/// 主列表和详情页都只调用这里，避免一边读 transcript、一边读 segment 后出现合计不一致。
enum QwenWorkSegmentParser {
    /// 只接受 `<session-id>/segments/*.jsonl`，排除同一 logs 根下的 runs 等其它诊断日志。
    static func files(under root: URL) throws -> [URL] {
        return try JSONLReader.findFiles(under: root) { url in
            url.pathExtension == "jsonl"
                && url.deletingLastPathComponent().lastPathComponent == "segments"
        }
    }

    static func parseFile(url: URL) throws -> [QwenWorkUsageEvent] {
        let segmentsDir = url.deletingLastPathComponent()
        let sessionId = segmentsDir.deletingLastPathComponent().lastPathComponent
        guard !sessionId.isEmpty else { return [] }

        var events: [QwenWorkUsageEvent] = []
        var seenRequestIds = Set<String>()
        var startedAt: [String: Date] = [:]     // request_id → 发出请求的时间（v0.3.47，速度列）

        try JSONLReader.forEachLine(at: url) { obj in
            if (obj["type"] as? String) == "model.request.started",
               let rid = obj["request_id"] as? String, !rid.isEmpty,
               let ts = (obj["ts"] as? String).flatMap(ISODateParser.parse) {
                startedAt[rid] = startedAt[rid] ?? ts
                return
            }
            guard (obj["type"] as? String) == "model.response.completed",
                  let requestId = obj["request_id"] as? String, !requestId.isEmpty,
                  let tsString = obj["ts"] as? String,
                  let timestamp = ISODateParser.parse(tsString),
                  let data = obj["data"] as? [String: Any]
            else { return }

            let promptTokens = nonNegativeInt(data["input_tokens"])
            let cacheRead = nonNegativeInt(data["cache_read_input_tokens"])
            let tokens = TokenBreakdown(
                // 千问办公当前走 OpenAI usage 转换：
                // input_tokens = prompt_tokens（已包含 cached_tokens），cache_read = cached_tokens。
                // usageBar 的 TokenBreakdown.input 语义是“净输入”，必须做差，否则一旦命中缓存会双算。
                input: max(0, promptTokens - cacheRead),
                output: nonNegativeInt(data["output_tokens"]),
                // ⚠️ 读真值，别写死 0。`cache_creation_input_tokens` 这个字段**是存在的**，
                // 只是本机 2026-08-04 实测的样本里厂商还没往里填（全 0）。写死 0 的话，
                // 哪天他们开始填就会静默漏算。
                // 🔸 一旦这里真出现非 0 值：详情页指标区要从 3 块补成 4 块
                //    （`ProviderDetailSpec` 里 "qwen-work" 的 metricRows），否则
                //    「总量」会不等于三块之和，用户会以为是算错了。
                cacheCreate5m: nonNegativeInt(data["cache_creation_input_tokens"]),
                cacheCreate1h: 0,
                cacheRead: cacheRead
            )
            // ⚠️ token 全 0 的事件**照样保留**（没开 QODERCN_EXPOSE_TOKEN_USAGE 时就是这样）。
            // 它不进 token 统计（写账本前另行过滤），但它证明「这个会话在这个时刻确实发过请求」——
            // 详情页要靠这些时间点算出会话区间，才能把服务端账单挂回会话。
            // 2026-08-04 踩过：丢掉 0-token 事件 → gate 开启前那次对话的积分永远匹配不上，
            // Hero 总额与「按会话」之和差了 1.2329，看起来就是"数字对不上"。

            // segment 理论上一请求只写一次 completed；仍按 request_id 防御性去重，
            // 避免日志重放/重复 append 导致永久虚高。
            guard seenRequestIds.insert(requestId).inserted else { return }

            let rawModel = (data["model"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let model = rawModel.flatMap { $0.isEmpty ? nil : $0 } ?? "(未知)"
            events.append(QwenWorkUsageEvent(
                sessionId: sessionId,
                requestId: requestId,
                timestamp: timestamp,
                date: DailyAggregator.dateString(for: timestamp),
                model: model,
                tokens: tokens,
                genMillis: startedAt[requestId].map { GenerationTiming.millis(from: $0, to: timestamp) }
            ))
        }

        return events
    }

    private static func nonNegativeInt(_ value: Any?) -> Int {
        guard let number = value as? NSNumber else { return 0 }
        return max(0, number.intValue)
    }
}

/// segment 按文件 mtime/size 缓存，但去重在合并所有文件后进行。
///
/// 同一会话重启后可能新增 segment 文件；如果尾部 completed 被重放，只按单文件去重仍会虚高。
/// 主列表与详情页共享这个 store，因此二者不仅共用 parser，也共用跨文件去重后的事件集合。
actor QwenWorkEventStore {
    static let shared = QwenWorkEventStore(checkpointDirectory:
        UsageRuntime.stateDirectory.appendingPathComponent("scan-checkpoints"))

    private struct CacheEntry {
        let mtime: Date
        let size: Int
        let events: [QwenWorkUsageEvent]
    }

    private var cache: [String: CacheEntry] = [:]
    private let checkpoints: ScanCheckpointStore

    init(checkpointDirectory: URL? = nil) {
        checkpoints = ScanCheckpointStore(directory: checkpointDirectory)
    }

    func events(under root: URL) throws -> [QwenWorkUsageEvent] {
        try ScanContext.checkCancellation()
        var combined: [QwenWorkUsageEvent] = []

        for url in try QwenWorkSegmentParser.files(under: root).sorted(by: { $0.path < $1.path }) {
            try ScanContext.checkCancellation()
            let path = url.path
            // 一个 segment 读不了：跳过它、用上次读到的事件（账本里每个请求一条，上次的数本来就留着）
            do {
            let meta = try ScanFileSnapshot.capture(at: url)
            if let cached = cache[path],
               cached.mtime == meta.mtime, cached.size == meta.size {
                combined.append(contentsOf: cached.events)
                ScanContext.current?.cacheHit()
                continue
            }

            let parsed: [QwenWorkUsageEvent]
            if let saved = try checkpoints.load(kind: "qwen-segments", source: url, snapshot: meta,
                                                version: 2, as: [QwenWorkUsageEvent].self) {
                parsed = saved
            } else {
                parsed = try QwenWorkSegmentParser.parseFile(url: url)
                try checkpoints.save(parsed, kind: "qwen-segments", source: url, snapshot: meta, version: 2)
            }
            cache[path] = CacheEntry(mtime: meta.mtime, size: meta.size, events: parsed)
            combined.append(contentsOf: parsed)
            } catch {
                try ScanContext.skipUnreadableFile(error)
                combined.append(contentsOf: cache[path]?.events ?? [])
            }
        }

        var seen = Set<String>()
        ScanContext.current?.setStage(.aggregating)
        return try combined
            .sorted { $0.timestamp < $1.timestamp }
            .filter { event in
                try ScanContext.checkCancellation()
                return seen.insert("\(event.sessionId)\u{0}\(event.requestId)").inserted
            }
    }

    func invalidate() {
        cache.removeAll()
    }
}

/// 千问办公 provider。
///
/// ## 日志里到底有哪些 token 字段（2026-08-04 全量扫描实测）
/// `model.response.completed` 与 `turn.finished` 的 data 各自只有这 4 个计量字段：
/// `input_tokens`（**含 cached**）/ `output_tokens` / `cache_read_input_tokens` /
/// `cache_creation_input_tokens`（字段在，本机样本恒 0）。
/// **没有 reasoning / thinking 字段**——Codex、OpenCode 那套"输出⊃思考"的拆分在千问这里不存在，
/// 别照搬。指标区因此只有 3 块。
///
/// ## 为什么读 segment，而不是 agents.db / transcript
/// - `agents.db.sub_chats.ext.contextUsageSnapshot` 是会被覆盖的「当前上下文窗口快照」，
///   不是逐轮历史账本，跨会话求和会漏算且语义错误。
/// - `projects/**/*.jsonl` 的 assistant 行是流式分片，同一 `message.id` 会重复；默认还没有 usage。
/// - segment 的 `model.response.completed` 是逐模型请求事件，给出 prompt / output / cache_read，
///   还有 request_id、模型和时间，能稳定去重和拆详情。当前 OpenAI usage 转换不提供缓存写。
///
/// token 真值受 CN SDK 的 `QODERCN_EXPOSE_TOKEN_USAGE=1` gate 控制。未开启时历史事件
/// 各列为 0，无法事后恢复；usageBar 的设置页会提示开启，只对之后的新请求生效。
public struct QwenWorkProvider: UsageProvider {
    public let id = "qwen-work"
    public let displayName = "千问办公"
    public let iconSymbol = "sparkles.rectangle.stack"
    public let brandColor = "#39D98A"

    private let sessionsRoot: URL
    private let ledger: FileMtimeCache
    private let detailScanner: QwenWorkDetailScanner

    public init(
        sessionsRoot: URL = UsageRuntime.sourceHomeDirectory
            .appendingPathComponent(".qwenworkcn/logs/sessions"),
        ledger: FileMtimeCache = .shared,
        detailScanner: QwenWorkDetailScanner = .shared
    ) {
        self.sessionsRoot = sessionsRoot
        self.ledger = ledger
        self.detailScanner = detailScanner
    }

    public func fetchDailyRecords() async throws -> [FileDailyRecord] {
        try ScanContext.checkCancellation()
        let events = try await QwenWorkEventStore.shared.events(under: sessionsRoot)
        // UsageViewModel 的主列表以 FileMtimeCache.allEntries() 为持久账本，
        // provider 返回值只用于调试计时。因此每个真实请求必须同时写入账本。
        //
        // 一请求一 key 有两个好处：
        // 1. 同一 request 被多个 segment 重放时覆盖同一条，不会翻倍；
        // 2. 原始 segment 轮转/删除后，已经发生的历史消耗仍保留。
        // 只有真的记到了 token 才写账本；0-token 事件仅用于会话区间（见 parseFile 的注释）。
        //
        // v0.3.41：**每个请求的明细和主列表数存进同一条记录**（积分不入账本——它来自联网账单且会原地增长，
        // 见 QwenWorkDetailScanner.allDetails 的说明）。此前明细是一条每轮按现存日志整份重算的合成记录，
        // 千问办公清理旧日志后（本机 2026-09-17 最早只剩 9/08）旧明细被覆盖掉，8/14 主列表 158,565 / 明细 98,587。
        let counted = events.filter { $0.tokens.total > 0 }
        // Include zero-token activity in the private credit-matching context, never in token totals.
        let details = try await detailScanner.detailRecords(for: events)
        for (event, detail) in zip(events, details) where event.tokens.total > 0 {
            try ScanContext.checkCancellation()
            guard await ledger.store(Self.ledgerEntry(from: event, detail: detail, sessionsRoot: sessionsRoot)) else {
                try ScanContext.checkCancellation()
                throw ScanFailure.readFailed
            }
        }
        try ScanContext.checkCancellation()
        // 退役旧的整份明细记录（与上面逐请求的明细重复，留着详情页会算两遍）。每轮都删，幂等。
        await ledger.removeEntry(forPath: "usagebar://detail-ledger/qwen-work")
        // v0.3.42：删掉旧版本留下的「只有主列表数、没有明细」的请求记录，让主列表与详情页一致。
        // 这类记录的日志已被千问办公清理（它看起来只留最近约 10 天），明细再也补不出来。用户 2026-09-17 拍板
        // 「为了一致性，删除」——宁可少一截历史，也不要两边对不上（同 v0.3.33 的「零特例」取舍）。
        // 上面的循环已给现存日志里的每个请求重写了带明细的记录，所以这里只会命中旧版本的记录；
        // 本机命中 2 条（8/14，共 59,978 token）。
        let requestLedgerPrefix = sessionsRoot
            .appendingPathComponent(".usagebar-request-ledger", isDirectory: true).path + "/"
        await ledger.remove { entry in
            entry.filePath.hasPrefix(requestLedgerPrefix) && !entry.records.isEmpty && entry.details.isEmpty
        }
        try await detailScanner.confirmCreditContext(events: events, details: details)
        return Self.dailyRecords(from: counted)
    }

    static func ledgerEntry(
        from event: QwenWorkUsageEvent,
        detail: FileDetailRecord,
        sessionsRoot: URL
    ) -> FileCacheEntry {
        let key = sessionsRoot
            .appendingPathComponent(".usagebar-request-ledger", isDirectory: true)
            .appendingPathComponent(event.sessionId, isDirectory: true)
            .appendingPathComponent(event.requestId)
            .path
        return FileCacheEntry(
            filePath: key,
            mtime: event.timestamp,
            size: event.tokens.total,
            records: [FileDailyRecord(
                provider: "qwen-work",
                date: event.date,
                token: event.tokens.total,
                cachedToken: event.tokens.cacheRead
            )],
            details: [detail]
        )
    }

    static func dailyRecords(from events: [QwenWorkUsageEvent]) -> [FileDailyRecord] {
        var totals: [String: Int] = [:]
        var cached: [String: Int] = [:]
        for event in events {
            totals[event.date, default: 0] += event.tokens.total
            cached[event.date, default: 0] += event.tokens.cacheRead
        }
        return totals.keys.sorted().map { date in
            FileDailyRecord(
                provider: "qwen-work",
                date: date,
                token: totals[date] ?? 0,
                cachedToken: cached[date] ?? 0
            )
        }
    }
}
