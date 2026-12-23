import Foundation
import usageBarCore

/// DeepSeek Harness（dsh）——读 `~/.dsh/sessions/<项目>/<会话>/session*.jsonl[.zstd]`，不联网。
///
/// 口径以 dsh 自己的用量统计（官方仓库 `packages/llm/token-meter`）为准，几条不照做就会算错的：
///
/// - **同一会话目录里新旧几代日志并存**：dsh 升级存储格式时写一份新的（`session.v4.jsonl.zstd`），旧的原样留着，
///   内容是重复的。只读**版本号最大**的那份；账本 key 也不带版本号，换代后覆盖同一条、不会叠成两份。
/// - **分叉会话开头抄了一段原会话的历史**，那段用量原会话已经记过，要去掉：第 0/1 代看文件头的 `seedLength`
///   （前多少条是抄来的）；第 2 代起看最后一条 `session/end-seed {inherited:true}`，它之前的都是抄来的。
/// - 一次请求的用量在 `assistant/message.data.usage`，缺了就取它内嵌流里最后一条 usage；失败 / 被打断的请求记在
///   `assistant/attempt`。同一步连续两条是同一次请求的更新（后一条替换前一条）；中间有 `llm/retry-started`
///   说明真的重发了一次，两次都算。
/// - 压缩上下文（`compaction/summary`）是一次单独的模型调用，另外计入。
/// - `inputTokens` 不含缓存；`outputTokens` 已含思考。
///
/// 子任务（`origin: subagent`）的用量归到发起它的会话名下，不在列表里散成一堆行。
public struct DshProvider: UsageProvider {
    public let id = "dsh"
    public let displayName = "DeepSeek Harness"
    public let iconSymbol = "terminal.fill"
    public let brandColor = "#4D6BFE"
    public var family: String? { nil }

    private let sessionsDir: URL
    private let cache: FileMtimeCache

    public init() {
        // DSH_HOME：dsh 官方支持的自定义目录；从访达启动拿不到终端里设的变量，自然走默认值
        let base: URL
        if !UsageRuntime.isIsolated,
           let custom = ProcessInfo.processInfo.environment["DSH_HOME"]?.trimmingCharacters(in: .whitespaces),
           !custom.isEmpty {
            base = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            base = UsageRuntime.sourceHomeDirectory.appendingPathComponent(".dsh")
        }
        self.init(dshHome: base, cache: .shared)
    }

    init(dshHome: URL, cache: FileMtimeCache) {
        self.sessionsDir = dshHome.appendingPathComponent("sessions")
        self.cache = cache
    }

    public func fetchDailyRecords() async throws -> [FileDailyRecord] {
        try ScanContext.checkCancellation()
        let files = try DshSessionFiles.list(sessionsDir: sessionsDir)
        let byId = Dictionary(files.map { ($0.directoryName, $0.url) }, uniquingKeysWith: { a, _ in a })

        var all: [FileDailyRecord] = []
        for file in files {
            try ScanContext.checkCancellation()
            guard let meta = FileMetadata.read(at: file.url.path) else { continue }
            if let hit = await cache.lookup(filePath: file.ledgerKey, mtime: meta.mtime, size: meta.size) {
                all += hit.records
                continue
            }
            do {
                let transcript = try DshTranscript.parse(url: file.url)
                let details = transcript.details(
                    providerId: id, sessionId: transcript.id ?? file.directoryName,
                    root: DshSessionFiles.rootSession(of: transcript, files: byId))
                let entry = FileCacheEntry(filePath: file.ledgerKey, mtime: meta.mtime, size: meta.size,
                                           records: CodexProvider.dailyRecords(from: details, provider: id),
                                           details: details)
                if await cache.store(entry) {
                    ScanContext.current?.committedUnit()
                    all += entry.records
                    continue
                }
                try ScanContext.checkCancellation()
            } catch {
                try ScanContext.skipUnreadableFile(error)   // 停止读取照常抛出；其余记一条提醒、跳过这个文件
            }
            all += await cache.entry(forPath: file.ledgerKey)?.records ?? []   // 读不了：沿用上次的数
        }
        return all
    }
}

/// 会话目录 → 该读哪个文件
enum DshSessionFiles {
    struct File: Sendable, Equatable {
        let url: URL
        let generation: Int
        var directoryName: String { url.deletingLastPathComponent().lastPathComponent }
        /// 不带版本号、不带压缩后缀：升级格式或改压缩设置后仍是同一条账本
        var ledgerKey: String { url.deletingLastPathComponent().appendingPathComponent("session").path }
    }

    /// `session.jsonl` = 第 0 代，`session.vN.jsonl` = 第 N 代；都可能带 `.zstd`。不认识的名字返回 nil
    /// （迁移途中的临时文件、锁文件）。
    static func generation(fileName: String) -> Int? {
        var name = fileName[...]
        if name.hasSuffix(".zstd") { name = name.dropLast(5) }
        guard name.hasPrefix("session."), name.hasSuffix("jsonl") else { return nil }
        let middle = name.dropFirst("session.".count).dropLast("jsonl".count)
        if middle.isEmpty { return 0 }
        guard middle.hasPrefix("v"), middle.hasSuffix("."), let n = Int(middle.dropFirst().dropLast()), n > 0
        else { return nil }
        return n
    }

    static func list(sessionsDir: URL) throws -> [File] {
        // 会话 id 转义后可能以 . 开头；目录名里的隐藏项也要看
        let urls = try JSONLReader.findFiles(under: sessionsDir, includeHidden: true) {
            generation(fileName: $0.lastPathComponent) != nil
        }
        var best: [String: File] = [:]
        for url in urls {
            let file = File(url: url, generation: generation(fileName: url.lastPathComponent) ?? 0)
            if let old = best[file.ledgerKey],
               (old.generation, old.url.path) >= (file.generation, file.url.path) { continue }
            best[file.ledgerKey] = file
        }
        return best.values.sorted { $0.ledgerKey < $1.ledgerKey }
    }

    /// 子任务沿「谁发起的」往上找到最外层会话。中途哪一级的日志不在了，就停在最后一个找得到的。
    static func rootSession(of transcript: DshTranscript, files: [String: URL]) -> String? {
        var root: String?
        var header = (origin: transcript.origin, parent: transcript.parentSession)
        var seen: Set<String> = [transcript.id ?? ""]
        while header.origin == "subagent", let parent = header.parent, !seen.contains(parent),
              let url = files[parent] {
            seen.insert(parent)
            root = parent
            guard let next = DshTranscript.readHeader(url: url) else { break }
            header = next
        }
        return root
    }
}

/// 一份 dsh 会话日志的解析结果
struct DshTranscript {
    struct Call: Equatable {
        var time: Date
        var model: String
        var tokens: TokenBreakdown
        var millis: Int?
    }

    private(set) var id: String?
    private(set) var cwd: String?
    private(set) var parentSession: String?
    private(set) var origin: String?
    private(set) var title: String?
    private(set) var firstPrompt: String?
    private(set) var calls: [Call] = []

    // —— 解析状态 ——
    private var version = 0
    private var createdAt = 0.0
    private var seedLength: Int?
    private var headerModel: String?
    /// 同一步的上一条用量在 `calls` 里的位置：下一条同 (turn, step) 的替换它
    private var slot: (turn: Int, step: Int, index: Int)?
    private var clock: (turn: Int, step: Int, time: Double)?

    static func parse(url: URL) throws -> DshTranscript {
        var t = DshTranscript()
        // 崩溃或正在写时最后一帧可能不完整：前面写完的照常算（dsh 自己恢复会话也是这样做的）
        try JSONLReader.forEachLine(at: url, toleratesTruncatedTail: true) { t.consume($0) }
        return t
    }

    static func readHeader(url: URL) -> (origin: String?, parent: String?)? {
        var t = DshTranscript()
        ScanContext.$current.withValue(nil) {
            _ = try? JSONLReader.forEachLine(at: url, toleratesTruncatedTail: true) {
                t.consume($0)
                throw JSONLReader.StopReading()
            }
        }
        return t.id == nil ? nil : (t.origin, t.parentSession)
    }

    mutating func consume(_ row: [String: Any]) {
        guard let type = row["type"] as? String else { return }
        if type == "session" {
            id = row["id"] as? String
            cwd = row["cwd"] as? String
            parentSession = row["parentSession"] as? String
            origin = row["origin"] as? String
            version = Self.int(row["version"]) ?? 0
            createdAt = (row["createdAt"] as? NSNumber)?.doubleValue ?? 0
            seedLength = Self.int(row["seedLength"])
            return
        }
        guard let data = row["data"] as? [String: Any] else { return }
        let time = (row["time"] as? NSNumber)?.doubleValue ?? 0
        let copied = isCopiedByOldFormat(seq: Self.int(row["seq"]), time: time)

        switch type {
        case "session/end-seed":
            // 第 2 代起：它之前的都是从原会话抄来的（标题 / 当前模型照样有效，不清）
            if version >= 2, data["inherited"] as? Bool == true {
                calls.removeAll()
                slot = nil
                clock = nil
            }
        case "request/header":
            let config = (data["header"] as? [String: Any])?["config"] as? [String: Any]
            headerModel = Self.nonEmpty(config?["model"]) ?? headerModel
        case "session/title":
            title = Self.nonEmpty(data["title"]) ?? title
        case "user/message":
            guard firstPrompt == nil, (data["source"] as? [String: Any])?["kind"] as? String == "user" else { return }
            let text = (data["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: " ")
            firstPrompt = Self.nonEmpty(text)
        case "step/start":
            if let (turn, step) = Self.position(data) { clock = (turn, step, time) }
        case "llm/retry-started":
            guard let (turn, step) = Self.position(data) else { return }
            if let s = slot, s.turn == turn, s.step == step { slot = nil }
            clock = (turn, step, time)
        case "assistant/message", "assistant/attempt", "assistant/chunk":
            guard !copied, time > 0, let (turn, step) = Self.position(data),
                  let tokens = Self.usage(type: type, data: data), tokens.total > 0 else { return }
            var call = Call(time: Date(timeIntervalSince1970: time / 1000),
                            model: servedModel(data) ?? headerModel ?? "unknown", tokens: tokens)
            if let c = clock, c.turn == turn, c.step == step { call.millis = Int(time - c.time) }
            if let s = slot, s.turn == turn, s.step == step {
                calls[s.index] = call
            } else {
                calls.append(call)
                slot = (turn, step, calls.count - 1)
            }
        case "compaction/summary":
            if let c = clock { clock = (c.turn, c.step, time) }   // 压缩花的时间不算进后面那条回复
            guard !copied, time > 0, let tokens = Self.breakdown(data["usage"]), tokens.total > 0 else { return }
            calls.append(Call(time: Date(timeIntervalSince1970: time / 1000),
                              model: Self.nonEmpty(data["model"]) ?? headerModel ?? "unknown", tokens: tokens))
        default:
            return
        }
    }

    /// 第 0/1 代的分叉。`seedLength` 缺失但有原会话时（早期版本漏写），靠时间认：抄来的行保留原来的时间，
    /// 一定早于这个会话的创建时间。
    private func isCopiedByOldFormat(seq: Int?, time: Double) -> Bool {
        guard version < 2 else { return false }
        if let seedLength { return (seq ?? Int.max) < seedLength }
        return parentSession != nil && createdAt > 0 && time < createdAt
    }

    /// 实际应答的模型优先于请求时写的名字（别名会被服务端换成真身）
    private func servedModel(_ data: [String: Any]) -> String? {
        guard let source = (data["message"] as? [String: Any])?["source"] as? [String: Any] else { return nil }
        let response = (source["replayState"] as? [String: Any])?["response"] as? [String: Any]
        return Self.nonEmpty(response?["responseModel"]) ?? Self.nonEmpty(source["model"])
    }

    private static func usage(type: String, data: [String: Any]) -> TokenBreakdown? {
        if type == "assistant/chunk" {   // 第 0/1 代：流的每一块单独一行
            guard let chunk = data["chunk"] as? [String: Any], chunk["type"] as? String == "usage" else { return nil }
            return breakdown(chunk["usage"])
        }
        if type == "assistant/message", let direct = breakdown(data["usage"]) { return direct }
        for record in (data["stream"] as? [[String: Any]] ?? []).reversed() {
            guard record["type"] as? String == "chunk", let chunk = record["chunk"] as? [String: Any],
                  chunk["type"] as? String == "usage" else { continue }
            return breakdown(chunk["usage"])
        }
        return nil
    }

    private static func breakdown(_ value: Any?) -> TokenBreakdown? {
        guard let u = value as? [String: Any] else { return nil }
        func n(_ key: String) -> Int { max(0, int(u[key]) ?? 0) }
        let output = n("outputTokens")
        return TokenBreakdown(input: n("inputTokens"), output: output, cacheCreate5m: n("cacheWriteTokens"),
                              cacheRead: n("cacheReadTokens"), reasoning: min(n("reasoningTokens"), output))
    }

    private static func position(_ data: [String: Any]) -> (Int, Int)? {
        guard let turn = int(data["turn"]), let step = int(data["step"]) else { return nil }
        return (turn, step)
    }

    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    // MARK: - 汇总成账本明细

    /// 按 (日期, 模型) 汇总。`root` 非 nil = 这是子任务：记到 `root` 名下、标题留空（用主会话自己的标题）。
    func details(providerId: String, sessionId: String, root: String?) -> [FileDetailRecord] {
        struct Key: Hashable { let date: String; let model: String }
        var sums: [Key: (tokens: TokenBreakdown, timing: GenerationTiming, last: Date)] = [:]
        for call in calls {
            let key = Key(date: DailyAggregator.dateString(for: call.time), model: call.model)
            var s = sums[key] ?? (TokenBreakdown(), GenerationTiming(), call.time)
            s.tokens.add(call.tokens)
            s.timing.add(output: call.tokens.output, millis: call.millis)
            s.last = max(s.last, call.time)
            sums[key] = s
        }
        let folder = cwd.map { ($0 as NSString).lastPathComponent }
        let shown = title ?? firstPrompt.map { String($0.prefix(60)) } ?? folder ?? ""
        return sums.map { key, s in
            FileDetailRecord(provider: providerId, date: key.date, sessionId: root ?? sessionId,
                             title: root == nil ? shown : "", model: key.model, lastActivity: s.last,
                             tokens: s.tokens, timing: s.timing)
        }.sorted { ($0.date, $0.model) < ($1.date, $1.model) }
    }
}
