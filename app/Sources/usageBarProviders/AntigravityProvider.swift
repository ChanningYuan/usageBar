import Foundation
import SQLite3
import usageBarCore

/// 反重力（Google Antigravity，桌面版 + `agy` 命令行）——读本机对话库，不联网、不碰 Google 登录。
///
/// 数据源 = `~/.gemini/<antigravity | antigravity-cli | antigravity-acp>/conversations/<对话 id>.db`（SQLite），
/// `gen_metadata` 表每行是一次模型调用，内容是没有公开说明的 protobuf（Google 的二进制格式）。
/// 字段含义来自开源项目 tokscale / CodexBar 对真实数据库的核对，usageBar 自己写的解析；
/// ⚠️ 官方没承诺格式不变，升级后若数字突然没了，先看 `AntigravityDB.call(from:)` 里的字段号。
///
/// 同一个对话可能在几个目录里各有一份（命令行打开桌面版的对话时会复制），按对话 id 合并、按应答 id 去重，只算一次。
public struct AntigravityProvider: UsageProvider {
    public let id = "antigravity"
    public let displayName = "Antigravity"
    public let iconSymbol = "arrow.up.circle.fill"
    public let brandColor = "#3186FF"
    public var family: String? { nil }

    private let home: URL
    private let cache: FileMtimeCache

    public init() { self.init(home: UsageRuntime.sourceHomeDirectory, cache: .shared) }

    init(home: URL, cache: FileMtimeCache) {
        self.home = home
        self.cache = cache
    }

    public func fetchDailyRecords() async throws -> [FileDailyRecord] {
        try ScanContext.checkCancellation()
        var all: [FileDailyRecord] = []
        let titles = AntigravityTitles.load(home: home)
        for conversation in try AntigravityConversation.discover(home: home) {
            try ScanContext.checkCancellation()
            let key = "usagebar://antigravity/\(conversation.id)"
            do {
                let stamp = try conversation.stamp()
                if let hit = await cache.lookup(filePath: key, mtime: stamp.mtime, size: stamp.size) {
                    all += hit.records
                    // 起标题、改名只写标题库，不动对话库：账本命中时也要核对一遍（同 Codex 侧栏改名）
                    if let title = titles.names[conversation.id], hit.details.contains(where: { $0.title != title }) {
                        await cache.store(FileCacheEntry(filePath: key, mtime: stamp.mtime, size: stamp.size,
                                                         records: hit.records,
                                                         details: hit.details.map { $0.retitled(title) }))
                    }
                    continue
                }
                let details = try conversation.details(providerId: id, titles: titles)
                let entry = FileCacheEntry(filePath: key, mtime: stamp.mtime, size: stamp.size,
                                           records: CodexProvider.dailyRecords(from: details, provider: id),
                                           details: details)
                if await cache.store(entry) {
                    ScanContext.current?.committedUnit()
                    all += entry.records
                    continue
                }
                try ScanContext.checkCancellation()
            } catch {
                try ScanContext.skipUnreadableFile(error)   // 停止读取照常抛出；其余记一条提醒、跳过这个对话
            }
            all += await cache.entry(forPath: key)?.records ?? []   // 读不了：沿用上次的数
        }
        return all
    }
}

/// 一次模型调用
struct AntigravityCall: Equatable {
    var time: Date?
    /// 原始模型 id；没写或只写了路由名 `gemini-default` 时为 nil，等 `AntigravityModelNames` 找回
    var model: String?
    /// 界面上显示的模型名（"Gemini 3.5 Flash (High)"）
    var label: String?
    var responseId: String?
    var index: Int?
    var tokens: TokenBreakdown
}

/// 一个对话在本机的全部文件
struct AntigravityConversation {
    let id: String
    var databases: [URL] = []
    /// 文字记录（`brain/<id>/.system_generated/logs/transcript.jsonl`）：取标题；库里没有用量时兜底
    var transcripts: [URL] = []

    static let roots = [".gemini/antigravity-cli", ".gemini/antigravity", ".gemini/antigravity-acp"]

    static func discover(home: URL) throws -> [AntigravityConversation] {
        var found: [String: AntigravityConversation] = [:]
        for root in roots.map({ home.appendingPathComponent($0) }) {
            for url in try JSONLReader.findFiles(under: root.appendingPathComponent("conversations"),
                                                 where: { $0.pathExtension == "db" }) {
                let id = url.deletingPathExtension().lastPathComponent
                found[id, default: .init(id: id)].databases.append(url)
            }
            // 只看固定位置，不整个遍历 brain（里面有截图、录屏等大文件）
            let brain = root.appendingPathComponent("brain")
            for id in (try? FileManager.default.contentsOfDirectory(atPath: brain.path)) ?? [] {
                let url = brain.appendingPathComponent("\(id)/.system_generated/logs/transcript.jsonl")
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                found[id, default: .init(id: id)].transcripts.append(url)
            }
        }
        return found.values.sorted { $0.id < $1.id }
    }

    /// 全部文件的最晚修改时间 + 总大小（库正在被使用时，新内容先写在旁边的 `-wal` 里，已算上）
    func stamp() throws -> (mtime: Date, size: Int) {
        var mtime = Date.distantPast, size = 0
        for url in databases {
            let s = try UsageSQLite.Snapshot.capture(path: url.path)
            mtime = max(mtime, s.mtime)
            size += s.size
        }
        for url in transcripts {
            guard let m = FileMetadata.read(at: url.path) else { continue }
            mtime = max(mtime, m.mtime)
            size += m.size
        }
        return (mtime, size)
    }

    func details(providerId: String, titles: AntigravityTitles = .init()) throws -> [FileDetailRecord] {
        var calls: [AntigravityCall] = []
        var seenResponses: Set<String> = [], seenIndexes: Set<Int> = []
        var workspace: String?
        var fallbackTime: Date?
        for url in databases {
            guard let content = try AntigravityDB.load(path: url.path) else { continue }
            workspace = workspace ?? content.workspace
            fallbackTime = fallbackTime ?? content.createdAt ?? FileMetadata.read(at: url.path)?.mtime
            var indexesHere: Set<Int> = []
            for call in content.calls {
                // 有应答 id 按它去重；没有的，跨文件按序号去重（同一个库里序号本来就不重复）
                if let r = call.responseId {
                    guard seenResponses.insert(r).inserted else { continue }
                } else if let i = call.index, seenIndexes.contains(i) {
                    continue
                }
                if let i = call.index { indexesHere.insert(i) }
                calls.append(call)
            }
            seenIndexes.formUnion(indexesHere)
        }

        var prompt: String?
        for url in transcripts {
            // 库里已经有用量就只要标题：第一条用户输入在文件开头，读到就停
            let t = try AntigravityTranscript.read(url: url, titleOnly: !calls.isEmpty)
            prompt = prompt ?? t.prompt
            if calls.isEmpty {
                calls = t.calls
                fallbackTime = fallbackTime ?? FileMetadata.read(at: url.path)?.mtime
            }
        }

        let names = AntigravityModelNames(calls)
        struct Key: Hashable { let date: String; let model: String }
        var sums: [Key: (tokens: TokenBreakdown, last: Date)] = [:]
        for call in calls {
            guard let time = call.time ?? fallbackTime else { continue }
            let key = Key(date: DailyAggregator.dateString(for: time), model: names.resolve(call))
            var s = sums[key] ?? (TokenBreakdown(), time)
            s.tokens.add(call.tokens)
            s.last = max(s.last, time)
            sums[key] = s
        }
        let title = titles.names[id] ?? prompt ?? titles.previews[id] ?? workspace ?? ""
        return sums.map { key, s in
            FileDetailRecord(provider: providerId, date: key.date, sessionId: id, title: title, model: key.model,
                             lastActivity: s.last, tokens: s.tokens)
        }.sorted { ($0.date, $0.model) < ($1.date, $1.model) }
    }
}

/// 反重力自己给对话起的标题（用户改名也写在这里），桌面版和命令行同一种存法：
/// `<根目录>/conversation_summaries.db` 优先，命令行的 `cache/conversation_metadata.json` 补缺。
/// 读法参考 Orca（MIT）与 magpie。标题读不到不影响用量，任何失败都当没有。
struct AntigravityTitles {
    var names: [String: String] = [:]
    /// 还没起标题时列表里显示的那句（用户的第一句话）
    var previews: [String: String] = [:]

    static func load(home: URL) -> AntigravityTitles {
        var result = AntigravityTitles()
        let roots = AntigravityConversation.roots.map { home.appendingPathComponent($0) }
        // 不带读取上下文：这里的失败不该算成「反重力读不到」
        ScanContext.$current.withValue(nil) {
            for root in roots { result.addSummaries(root.appendingPathComponent("conversation_summaries.db").path) }
        }
        for root in roots { result.addMetadata(root.appendingPathComponent("cache/conversation_metadata.json")) }
        return result
    }

    private mutating func addSummaries(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let rows = try? UsageSQLite.read(path: path) { db -> [(id: String, title: String?, preview: String?)] in
            let columns = try strings(db, "SELECT name, NULL, NULL FROM pragma_table_info('conversation_summaries')").map(\.id)
            guard columns.contains("conversation_id"), columns.contains("title") else { return [] }
            let preview = columns.contains("preview") ? "substr(preview, 1, 200)" : "NULL"
            return try strings(db, "SELECT conversation_id, substr(title, 1, 200), \(preview) FROM conversation_summaries")
        }
        for row in rows ?? [] {
            if names[row.id] == nil { names[row.id] = row.title.flatMap(Self.clean) }
            if previews[row.id] == nil { previews[row.id] = row.preview.flatMap(Self.clean) }
        }
    }

    private mutating func addMetadata(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let conversations = json["conversations"] as? [String: Any] else { return }
        for (id, value) in conversations where names[id] == nil {
            let summary = (value as? [String: Any])?["summary"] as? [String: Any]
            names[id] = (summary?["Title"] as? String).flatMap(Self.clean)
        }
    }

    private func strings(_ db: OpaquePointer, _ sql: String) throws -> [(id: String, title: String?, preview: String?)] {
        let stmt = try UsageSQLite.prepare(sql, database: db)
        defer { sqlite3_finalize(stmt) }
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        var rows: [(id: String, title: String?, preview: String?)] = []
        while try UsageSQLite.next(stmt) {
            if let id = text(0) { rows.append((id, text(1), text(2))) }
        }
        return rows
    }

    /// 多行、连续空白压成一行；全是空白算没有
    private static func clean(_ s: String) -> String? {
        let line = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : line
    }
}

/// 有些行没写模型 id、只写了路由名或界面显示名。只在同一个对话里有证据时才认，不猜。
struct AntigravityModelNames {
    private var byLabel: [String: String] = [:]
    private var sole: String?

    init(_ calls: [AntigravityCall]) {
        var candidates: [String: Set<String>] = [:]
        for call in calls {
            guard let model = call.model, let label = call.label else { continue }
            candidates[label, default: []].insert(model)
        }
        for (label, models) in candidates {
            // 同一显示名下的几个机器名只要价目相同就是同一个模型
            if Set(models.map { UnifiedPricing.canonicalId($0) }).count == 1 { byLabel[label] = models.sorted()[0] }
        }
        let known = Set(calls.compactMap(\.model))
        let labels = byLabel
        // 整个对话只出现过一个模型、且没有认不出的显示名，剩下没写的才算它
        if known.count == 1, calls.allSatisfy({ $0.model != nil || $0.label.map { labels[$0] != nil } ?? true }) {
            sole = known.first
        }
    }

    func resolve(_ call: AntigravityCall) -> String {
        if let model = call.model { return model }
        guard let label = call.label else { return sole ?? "unknown" }
        return byLabel[label] ?? Self.slug(label)
    }

    /// "Gemini 3.5 Flash (High)" → "gemini-3.5-flash-high"
    static func slug(_ label: String) -> String {
        let parts = label.lowercased().split { !($0.isLetter || $0.isNumber || $0 == ".") }
        return parts.isEmpty ? "unknown" : parts.joined(separator: "-")
    }
}

/// 对话库读取
enum AntigravityDB {
    struct Content {
        var calls: [AntigravityCall] = []
        var workspace: String?
        var createdAt: Date?
    }

    /// 不是对话库（没有 `gen_metadata` 表）返回 nil
    static func load(path: String) throws -> Content? {
        try UsageSQLite.read(path: path) { db -> Content? in
            let tables = try tableNames(db)
            guard tables.contains("gen_metadata") else { return nil }
            var content = Content()
            if tables.contains("trajectory_metadata_blob") {
                try blobs(db, "SELECT 0, data FROM trajectory_metadata_blob LIMIT 1") { _, data in
                    let meta = ProtoMessage(data)
                    content.createdAt = meta.message(2).flatMap(timestamp)
                    content.workspace = meta.message(1)?.string(1).flatMap(folderName)
                }
            }
            try blobs(db, "SELECT idx, data FROM gen_metadata ORDER BY idx") { index, data in
                if let call = call(from: data, index: index) { content.calls.append(call) }
            }
            if content.calls.contains(where: { $0.time == nil }), tables.contains("steps") {
                try fillTimes(db, &content.calls)
            }
            return content
        }
    }

    /// `gen_metadata` 一行 → 一次调用。字段号（`#1.#4` = 用量）：#2 未缓存输入、#3 输出合计、#4 缓存写、
    /// #5 缓存读、#9 思考、#10 正文输出、#11 应答 id；`#1.#19` 模型 id、`#1.#21` 显示名、`#1.#9.#4` 时间。
    static func call(from data: Data, index: Int?) -> AntigravityCall? {
        guard let chat = ProtoMessage(data).message(1), let usage = chat.message(4) else { return nil }
        let thinking = usage.int(9)
        // 正文输出缺失时用合计减思考；两者都给了以分项为准
        let text = usage.int(10) > 0 ? usage.int(10) : max(usage.int(3) - thinking, 0)
        let tokens = TokenBreakdown(input: usage.int(2), output: text + thinking, cacheCreate5m: usage.int(4),
                                    cacheRead: usage.int(5), reasoning: thinking)
        guard tokens.total > 0 else { return nil }
        let model = chat.string(19)
        return AntigravityCall(time: chat.message(9)?.message(4).flatMap(timestamp),
                               model: model?.lowercased() == "gemini-default" ? nil : model,
                               label: chat.string(21), responseId: usage.string(11), index: index, tokens: tokens)
    }

    /// 1.1.18 起 `gen_metadata` 不再带时间：到 `steps` 表按应答 id / 序号找对应那一步的时间
    private static func fillTimes(_ db: OpaquePointer, _ calls: inout [AntigravityCall]) throws {
        var byResponse: [String: Date] = [:], byIndex: [Int: Date] = [:]
        try blobs(db, "SELECT 0, metadata FROM steps WHERE step_type = 15 AND metadata IS NOT NULL") { _, data in
            let meta = ProtoMessage(data)
            guard let time = meta.message(1).flatMap(timestamp) else { return }
            if let r = meta.message(9)?.string(11) { byResponse[r] = time }
            if let i = meta.message(20)?.varint(3), let index = Int(exactly: i) { byIndex[index] = time }
        }
        for i in calls.indices where calls[i].time == nil {
            calls[i].time = calls[i].responseId.flatMap { byResponse[$0] } ?? calls[i].index.flatMap { byIndex[$0] }
        }
    }

    private static func tableNames(_ db: OpaquePointer) throws -> Set<String> {
        let stmt = try UsageSQLite.prepare("SELECT name FROM sqlite_master WHERE type = 'table'", database: db)
        defer { sqlite3_finalize(stmt) }
        var names: Set<String> = []
        while try UsageSQLite.next(stmt) {
            if let c = sqlite3_column_text(stmt, 0) { names.insert(String(cString: c)) }
        }
        return names
    }

    private static func blobs(_ db: OpaquePointer, _ sql: String, _ body: (Int?, Data) -> Void) throws {
        let stmt = try UsageSQLite.prepare(sql, database: db)
        defer { sqlite3_finalize(stmt) }
        while try UsageSQLite.next(stmt) {
            guard let bytes = sqlite3_column_blob(stmt, 1) else { continue }
            let index = sqlite3_column_type(stmt, 0) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 0))
            body(index, Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1))))
        }
    }

    /// `{#1 秒, #2 纳秒}`；不在 2020～2100 年之间的当没有（字段含义变了时别把用量记到 1970 年）
    static func timestamp(_ m: ProtoMessage) -> Date? {
        guard let s = m.varint(1), (1_577_836_800...4_102_444_800).contains(s) else { return nil }
        return Date(timeIntervalSince1970: Double(s) + Double(min(m.varint(2) ?? 0, 999_999_999)) / 1e9)
    }

    /// `file:///Users/me/my%20app` → "my app"
    static func folderName(_ uri: String) -> String? {
        let path = uri.hasPrefix("file://") ? String(uri.dropFirst("file://".count)) : uri
        let name = ((path.removingPercentEncoding ?? path) as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }
}

/// 文字记录：每行一步。
enum AntigravityTranscript {
    static func read(url: URL, titleOnly: Bool) throws -> (prompt: String?, calls: [AntigravityCall]) {
        var prompt: String?
        var calls: [AntigravityCall] = []
        var positions: [Int: Int] = [:]
        do {
            try JSONLReader.forEachLine(at: url) { row in
                switch row["type"] as? String {
                case "USER_INPUT":
                    if prompt == nil { prompt = (row["content"] as? String).flatMap(cleanPrompt) }
                    if titleOnly, prompt != nil { throw JSONLReader.StopReading() }
                case "PLANNER_RESPONSE" where !titleOnly:
                    guard let call = call(from: row) else { return }
                    // 同一步写了多次（边生成边更新）只留最后一次
                    if let i = call.index, let at = positions[i] {
                        calls[at] = call
                    } else {
                        if let i = call.index { positions[i] = calls.count }
                        calls.append(call)
                    }
                default: return
                }
            }
        } catch is JSONLReader.StopReading {}
        return (prompt, calls)
    }

    private static func call(from row: [String: Any]) -> AntigravityCall? {
        func n(_ key: String) -> Int { max(0, (row[key] as? NSNumber)?.intValue ?? 0) }
        let thinking = n("thinking_output_tokens")
        let text = n("response_output_tokens") > 0 ? n("response_output_tokens") : max(n("output_tokens") - thinking, 0)
        let write = row["cache_write_tokens"] != nil ? n("cache_write_tokens") : n("cache_creation_tokens")
        let tokens = TokenBreakdown(input: n("input_tokens"), output: text + thinking, cacheCreate5m: write,
                                    cacheRead: n("cache_read_tokens"), reasoning: thinking)
        guard tokens.total > 0 else { return nil }
        let model = (row["model"] as? String).flatMap { $0.isEmpty || $0.lowercased() == "gemini-default" ? nil : $0 }
        return AntigravityCall(time: (row["created_at"] as? String).flatMap(ISODateParser.parse), model: model,
                               label: nil, responseId: nil, index: (row["step_index"] as? NSNumber)?.intValue,
                               tokens: tokens)
    }

    /// 用户输入外面包着一层 `<USER_REQUEST>`，后面还跟着系统附加的环境信息；只要用户写的那句
    static func cleanPrompt(_ content: String) -> String? {
        var text = content[...]
        if let open = text.range(of: "<USER_REQUEST>") {
            text = text[open.upperBound...]
            if let close = text.range(of: "</USER_REQUEST>") { text = text[..<close.lowerBound] }
        }
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return line.map { String($0.prefix(60)) }
    }
}

/// 只够用的 protobuf 读取：按字段号取值，坏数据读到哪算哪，不崩。
struct ProtoMessage {
    private enum Value { case varint(UInt64), bytes(Data) }
    private var fields: [(number: Int, value: Value)] = []

    init(_ data: Data) {
        let bytes = [UInt8](data)
        var i = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 70, by: 7) {
                guard i < bytes.count else { return nil }
                let b = bytes[i]
                i += 1
                if shift < 64 { result |= UInt64(b & 0x7F) << shift }
                if b & 0x80 == 0 { return result }
            }
            return nil
        }
        while i < bytes.count {
            guard let tag = varint(), let number = Int(exactly: tag >> 3), number > 0 else { return }
            switch tag & 7 {
            case 0:
                guard let v = varint() else { return }
                fields.append((number, .varint(v)))
            case 1: i += 8
            case 5: i += 4
            case 2:
                guard let raw = varint(), let length = Int(exactly: raw), length <= bytes.count - i else { return }
                fields.append((number, .bytes(Data(bytes[i..<(i + length)]))))
                i += length
            default: return
            }
        }
    }

    func varint(_ number: Int) -> UInt64? {
        for f in fields where f.number == number { if case .varint(let v) = f.value { return v } }
        return nil
    }

    func bytes(_ number: Int) -> Data? {
        for f in fields where f.number == number { if case .bytes(let d) = f.value { return d } }
        return nil
    }

    func message(_ number: Int) -> ProtoMessage? { bytes(number).map { ProtoMessage($0) } }

    func string(_ number: Int) -> String? {
        guard let s = bytes(number).flatMap({ String(data: $0, encoding: .utf8) })?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// token 数：缺失为 0；大得离谱（「未设置」常写成全 1）也当 0
    func int(_ number: Int) -> Int {
        guard let v = varint(number), v < 1_000_000_000_000 else { return 0 }
        return Int(v)
    }
}
