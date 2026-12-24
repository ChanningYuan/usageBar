import Foundation

/// 一个 session / model 的 5 列 token 拆分（精确计费用）。
///
/// 5 列取自 Claude transcript 的 `message.usage`：
///   - input  = `input_tokens`（净输入）
///   - output = `output_tokens`
///   - cacheCreate5m / 1h = `cache_creation.ephemeral_5m_input_tokens` / `ephemeral_1h_input_tokens`
///   - cacheRead = `cache_read_input_tokens`（命中读取）
///
/// 拆 5m / 1h 是因为缓存写入两档倍率不同（1.25× / 2×，见 `ClaudePricing`），合一算会不准。
///
/// **Codex 复用同一结构（字段语义映射）**：Codex 无缓存写 / 无 5m-1h 拆分，四维口径为
///   - `input`     = `input_tokens − cached_input_tokens`（净输入，真正新喂进去的）
///   - `cacheRead` = `cached_input_tokens`（缓存命中读，input 的子集）
///   - `output`    = `output_tokens`（含 reasoning）
///   - `reasoning` = `reasoning_output_tokens`（思考，output 的子集，**不计入 total**）
///   - `cacheCreate5m / 1h` 恒 0
///  这样 `total = input + output + cacheRead = input_tokens + output_tokens`，与 Codex 口径自洽。
public struct TokenBreakdown: Sendable, Equatable, Codable {
    public var input: Int
    public var output: Int
    public var cacheCreate5m: Int
    public var cacheCreate1h: Int
    public var cacheRead: Int
    /// 思考 token（Codex `reasoning_output_tokens`，output 的子集）。Claude 恒 0。**不计入 `total`**。
    public var reasoning: Int

    public init(input: Int = 0, output: Int = 0,
                cacheCreate5m: Int = 0, cacheCreate1h: Int = 0, cacheRead: Int = 0,
                reasoning: Int = 0) {
        self.input = input
        self.output = output
        self.cacheCreate5m = cacheCreate5m
        self.cacheCreate1h = cacheCreate1h
        self.cacheRead = cacheRead
        self.reasoning = reasoning
    }

    /// 缓存写入合计（5m + 1h），展示层「缓存写」一格用。
    public var cacheCreate: Int { cacheCreate5m + cacheCreate1h }

    /// 总 token（与主进度条口径一致：input + output + cacheCreate + cacheRead）。
    public var total: Int { input + output + cacheCreate5m + cacheCreate1h + cacheRead }

    /// 缓存命中读取分量（= cacheRead，进度条浅色段口径）。
    public var cached: Int { cacheRead }

    /// 全部输入：没走缓存的 + 缓存写 + 缓存读。
    public var totalInput: Int { input + cacheCreate + cacheRead }

    /// 缓存命中率 = 缓存读 / 全部输入（v0.3.51 起全 app 只有这一个口径，主列表见 `StatRecord.hitRate`）。
    /// 输出不可能命中缓存，不进分母；此前除以总量，回答越长命中率越低，和 dsh 等工具自己的数对不上。
    public var hitRate: Double {
        totalInput > 0 ? Double(cacheRead) / Double(totalInput) : 0
    }

    public mutating func add(_ o: TokenBreakdown) {
        input += o.input
        output += o.output
        cacheCreate5m += o.cacheCreate5m
        cacheCreate1h += o.cacheCreate1h
        cacheRead += o.cacheRead
        reasoning += o.reasoning
    }

    public static func + (a: TokenBreakdown, b: TokenBreakdown) -> TokenBreakdown {
        var r = a; r.add(b); return r
    }
}

/// 分会话明细行（详情页「按会话」列表一行）。
public struct SessionDetailRecord: Sendable, Equatable, Identifiable {
    public let sessionId: String
    /// 可读标题：ai-title → 首条用户输入 → cwd 目录名 兜底
    public let title: String
    /// 副标题 = 会话短 ID（见 `SessionShortID`）；个别来源换成自己的说明文字
    public let subtitle: String
    /// 最后活动时间（按时间排序用）
    public let lastActivity: Date
    public let tokens: TokenBreakdown
    /// ≈$ 等效 API 花费
    public let cost: Double
    public let credits: CreditUsage?
    public let models: [ModelDetailRecord]
    /// 其中查不到价目、没算进 `cost` 的 token（只对按价目表算钱的来源有意义）
    public let unpricedTokens: Int

    public var id: String { sessionId }

    public init(sessionId: String, title: String, subtitle: String,
                lastActivity: Date, tokens: TokenBreakdown, cost: Double,
                credits: CreditUsage? = nil, models: [ModelDetailRecord] = [], unpricedTokens: Int = 0) {
        self.sessionId = sessionId
        self.title = title
        self.subtitle = subtitle
        self.lastActivity = lastActivity
        self.tokens = tokens
        self.cost = cost
        self.credits = credits
        self.models = models
        self.unpricedTokens = unpricedTokens
    }
}

/// 会话短 ID：取**后** 8 位。各家 ID 的开头常是固定前缀或时间（dsh 的 `session-…`、Codex 的时间戳），
/// 取前 8 位会撞在一起（本机 185 个 Codex 会话撞了 13 个，取后 8 位为 0）。
public enum SessionShortID {
    public static func make(_ id: String) -> String { String(id.suffix(8)) }

    /// 一批会话一起取：仍有重复的那几个每次多取 4 位，直到分得开
    public static func make(all ids: some Sequence<String>) -> [String: String] {
        var result: [String: String] = [:]
        var pending = Set(ids)
        var length = 8
        while !pending.isEmpty {
            let groups = Dictionary(grouping: pending) { String($0.suffix(length)) }
            pending = []
            for (short, members) in groups {
                // 整个 ID 都用上了就到头（一个恰好是另一个的结尾）
                for id in members {
                    if members.count == 1 || id.count <= length { result[id] = short } else { pending.insert(id) }
                }
            }
            length += 4
        }
        return result
    }
}

/// 分模型明细行（详情页「按模型」列表一行）。
public struct ModelDetailRecord: Sendable, Equatable, Identifiable {
    /// 日志原始 model id；详情页原样展示，不做厂商命名格式化。
    public let modelId: String
    public let tokens: TokenBreakdown
    public let cost: Double
    public let credits: CreditUsage?
    public let displayName: String?
    public let unpricedTokens: Int
    /// 该模型在窗口内有计时回复的输出 token / 耗时合计（v0.3.47，「按模型」速度列）。
    /// nil = 一条带耗时的回复都没有（旧记录 / 不支持的来源），那一格留空。
    public let timing: GenerationTiming?

    public var id: String { modelId }
    public var hitRate: Double { tokens.hitRate }
    /// 平均每秒输出的 token 数；没有计时回复时为 nil
    public var tokensPerSecond: Double? { timing?.tokensPerSecond }

    public init(modelId: String, tokens: TokenBreakdown, cost: Double,
                credits: CreditUsage? = nil, displayName: String? = nil,
                timing: GenerationTiming? = nil, unpricedTokens: Int = 0) {
        self.unpricedTokens = unpricedTokens
        self.modelId = modelId
        self.tokens = tokens
        self.cost = cost
        self.credits = credits
        self.displayName = displayName
        self.timing = timing
    }
}

/// 分来源明细行（Claude Code 详情页「按来源」列表一行）。
public struct SourceDetailRecord: Sendable, Equatable, Identifiable {
    public let source: ClaudeSource
    public let tokens: TokenBreakdown
    public let cost: Double
    /// 其中查不到价目、没算进 `cost` 的 token
    public let unpricedTokens: Int

    public var id: String { source.rawValue }
    public var hitRate: Double { tokens.hitRate }

    public init(source: ClaudeSource, tokens: TokenBreakdown, cost: Double, unpricedTokens: Int = 0) {
        self.unpricedTokens = unpricedTokens
        self.source = source
        self.tokens = tokens
        self.cost = cost
    }
}

/// 某 provider 在某窗口的完整明细（drill-in 详情页的唯一数据源）。
public struct ProviderDetail: Sendable, Equatable {
    public let providerId: String
    /// 窗口 id（"today" / "thisWeek" / ...），与当前选中周期一致
    public let windowId: String
    /// Hero 合计
    public let tokens: TokenBreakdown
    /// ≈$ 等效 API 花费合计
    public let cost: Double
    public let credits: CreditUsage?
    /// 金额数据是否已成功取得。默认 true；用于区分“真实为 0”和“尚未同步”（千问办公积分）。
    public let costAvailable: Bool
    /// 金额最后一次成功同步的时刻（千问办公积分）。`costAvailable == false` 而它非空 = 显示的是缓存，
    /// UI 要标「截至 HH:mm」而不是当实时数（2026-09-12 用户拍板 1a）。
    public let costSyncedAt: Date?
    /// Pi 的美元分项。实付和分项不一致或分项不全时不做摊分。
    public let dollarBreakdown: DollarBreakdown?
    /// 分来源（固定顺序：官方直连 → 中转/代理；无流量来源不输出）
    public let sources: [SourceDetailRecord]
    /// 分模型（token 降序），已过滤 `<synthetic>`
    public let models: [ModelDetailRecord]
    /// 分会话（默认 token 降序；UI 可切时间序）
    public let sessions: [SessionDetailRecord]

    public var hitRate: Double { tokens.hitRate }
    public var sourceCount: Int { sources.count }
    public var modelCount: Int { models.count }
    public var sessionCount: Int { sessions.count }

    /// 其中查不到价目、没算进 `cost` 的 token（只对按价目表算钱的来源有意义）
    public let unpricedTokens: Int

    public init(providerId: String, windowId: String, tokens: TokenBreakdown,
                cost: Double, costAvailable: Bool = true, costSyncedAt: Date? = nil,
                sources: [SourceDetailRecord] = [],
                models: [ModelDetailRecord], sessions: [SessionDetailRecord],
                credits: CreditUsage? = nil, unpricedTokens: Int = 0,
                dollarBreakdown: DollarBreakdown? = nil) {
        self.dollarBreakdown = dollarBreakdown
        self.unpricedTokens = unpricedTokens
        self.providerId = providerId
        self.windowId = windowId
        self.tokens = tokens
        self.cost = cost
        self.credits = credits
        self.costAvailable = costAvailable
        self.costSyncedAt = costSyncedAt
        self.sources = sources
        self.models = models
        self.sessions = sessions
    }

    public static func empty(providerId: String, windowId: String) -> ProviderDetail {
        ProviderDetail(providerId: providerId, windowId: windowId,
                       tokens: TokenBreakdown(), cost: 0, models: [], sessions: [])
    }
}
