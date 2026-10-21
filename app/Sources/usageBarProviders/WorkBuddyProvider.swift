import Foundation
import usageBarCore

/// WorkBuddy provider（mtime 增量版）
///
/// 数据源：`~/.workbuddy/projects/<工程>/<sessionId>.jsonl`（Claude Code 风格会话记录）
/// 每行一个 JSON，token 在 `type=="message" && role=="assistant"` 行的
/// `providerData.rawUsage` 里（OpenAI 兼容字段 + 扩展）。
///
/// 与 ClaudeCodeProvider 几乎同构，区别：
///   1. 路径 `~/.workbuddy/projects` 而非 `~/.claude/projects`
///   2. usage 在 `providerData.rawUsage`（OpenAI 命名：prompt_tokens / completion_tokens），
///      不是 `message.usage`（Anthropic 命名：input_tokens / output_tokens）
///   3. `timestamp` 是 **epoch 毫秒整数**，不是 ISO 字符串
///
/// 调研依据见 docs/0601-WorkBuddy计量/workbuddy-token-research.md（本机 WorkBuddy 4.24.3 实测）。
public struct WorkBuddyProvider: UsageProvider {
    public let id = "workbuddy"
    public let displayName = "WorkBuddy"
    public let iconSymbol = "hammer.circle.fill"
    public let brandColor = "#5B5BD6"

    private var projectsDir: URL {
        let home = UsageRuntime.sourceHomeDirectory
        return home.appendingPathComponent(".workbuddy/projects")
    }

    public init() {}

    public func fetchDailyRecords() async throws -> [FileDailyRecord] {
        try ScanContext.checkCancellation()
        let checkpoints = ScanCheckpointStore(directory:
            UsageRuntime.stateDirectory.appendingPathComponent("scan-checkpoints"))
        let jsonlFiles = try JSONLReader.findFiles(under: projectsDir) { url in
            url.pathExtension == "jsonl"
        }
        // No current source does not invalidate history retained from earlier reads.
        guard !jsonlFiles.isEmpty else { return [] }

        var allRecords: [FileDailyRecord] = []
        var entries: [FileCacheEntry] = []
        var snapshots: [(URL, ScanFileSnapshot)] = []
        for url in jsonlFiles {
            try ScanContext.checkCancellation()
            let path = url.path
            let meta = try ScanFileSnapshot.capture(at: url)
            snapshots.append((url, meta))

            if let entry = await FileMtimeCache.shared.lookup(filePath: path, mtime: meta.mtime, size: meta.size) {
                allRecords.append(contentsOf: entry.records)
                continue
            }

            let records: [FileDailyRecord]
            if let saved = try checkpoints.load(kind: "workbuddy-daily", source: url, snapshot: meta,
                                                version: 1, as: [FileDailyRecord].self) {
                records = saved
            } else {
                records = try parseFile(url: url)
                try meta.verifyUnchanged(at: url)
                try checkpoints.save(records, kind: "workbuddy-daily", source: url, snapshot: meta, version: 1)
            }
            try meta.verifyUnchanged(at: url)
            let entry = FileCacheEntry(filePath: path, mtime: meta.mtime, size: meta.size, records: records)
            entries.append(entry)
            allRecords.append(contentsOf: records)
        }



        // v0.3.33：明细落进持久账本（详情页从此读账本，源被清理/锁住也能展开）。
        // ⚠️ 必须在**所有** return 之前写：命中 mtime 缓存的快路径也要写，
        // 否则第二轮起明细就不再更新（首扫时数据源没就绪的 provider 会永远空着）。
        let details = try await WorkBuddyDetailScanner.shared.allDetails(urls: jsonlFiles)
        // 两遍读取都完成且源文件未变，才一次提交主列表与明细；停止/失败保留旧账。
        for (url, snapshot) in snapshots {
            try ScanContext.checkCancellation()
            try snapshot.verifyUnchanged(at: url)
        }
        entries.append(FileCacheEntry(
            filePath: "usagebar://detail-ledger/workbuddy", mtime: Date(), size: details.count,
            records: [], details: details))
        try ScanContext.checkCancellation()
        guard await FileMtimeCache.shared.storeBatch(entries) else {
            try ScanContext.checkCancellation()
            throw ScanFailure.readFailed
        }
        return allRecords
    }

    /// 解析单个 session jsonl，按日聚合 assistant message 的 rawUsage。
    private func parseFile(url: URL) throws -> [FileDailyRecord] {
        var dailyTotals: [String: Int] = [:]
        var dailyCached: [String: Int] = [:]

        try JSONLReader.forEachLine(at: url) { obj in
            guard (obj["type"] as? String) == "message",
                  (obj["role"] as? String) == "assistant",
                  let providerData = obj["providerData"] as? [String: Any],
                  let usage = providerData["rawUsage"] as? [String: Any]
            else { return }

            // timestamp 是 epoch 毫秒（Int），转 Date
            guard let ts = Self.parseEpochMillis(obj["timestamp"]) else { return }

            // OpenAI 兼容命名；rawUsage.prompt_tokens 已含 cache（子集内含，同 Codex/QoderIde）
            let prompt = (usage["prompt_tokens"] as? Int) ?? 0
            let completion = (usage["completion_tokens"] as? Int) ?? 0
            let total = prompt + completion
            if total == 0 { return }

            // ★命中读取权威字段 = prompt_cache_hit_tokens（同事机实测钉死；prompt 子集）。
            // ⚠️ 勿用顶层 cached_tokens（=0 是坑）、勿用 cache_read_input_tokens（该 provider 恒0）。
            let cachedHit = (usage["prompt_cache_hit_tokens"] as? Int) ?? 0

            let date = DailyAggregator.dateString(for: ts)
            dailyTotals[date, default: 0] += total
            dailyCached[date, default: 0] += min(cachedHit, total)   // 子集，防御性 clamp
        }

        return dailyTotals.map { (date, token) in
            FileDailyRecord(provider: id, date: date, token: token, cachedToken: dailyCached[date] ?? 0)
        }
    }

    /// 把 JSON 里的 epoch 毫秒（可能是 Int / Double / NSNumber）转成 Date。
    private static func parseEpochMillis(_ value: Any?) -> Date? {
        let ms: Double
        if let i = value as? Int {
            ms = Double(i)
        } else if let d = value as? Double {
            ms = d
        } else if let n = value as? NSNumber {
            ms = n.doubleValue
        } else {
            return nil
        }
        guard ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000.0)
    }

}
