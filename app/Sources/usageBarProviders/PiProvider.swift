import Foundation
import usageBarCore

/// Pi CLI. The on-disk session tree is the source of truth, not the exported event stream.
/// https://docs.earendil.com/pi/latest/session-format
public struct PiProvider: UsageProvider {
    public static let auxiliaryGroup = "工具与摘要"
    public let id = "pi"
    public let displayName = "Pi"
    public let iconSymbol = "terminal.fill"
    public let brandColor = "#7862D4"

    private let directory: URL
    private let cache: FileMtimeCache

    public init() {
        self.init(directory: Self.sessionsDirectory, cache: .shared)
    }

    init(directory: URL, cache: FileMtimeCache) {
        self.directory = directory
        self.cache = cache
    }

    // Presence checks and refreshes must use the same directory. Test builds never
    // follow settings or environment overrides into a real user's session tree.
    static let sessionsDirectory = resolveDirectory(
        home: UsageRuntime.sourceHomeDirectory,
        environment: ProcessInfo.processInfo.environment,
        isolated: UsageRuntime.isIsolated)

    static func resolveDirectory(home: URL, environment: [String: String], isolated: Bool) -> URL {
        let defaultAgent = home.appendingPathComponent(".pi/agent", isDirectory: true)
        if isolated { return defaultAgent.appendingPathComponent("sessions", isDirectory: true) }

        func directory(_ path: String?) -> URL? {
            guard let path, !path.isEmpty else { return nil }
            let url: URL
            if path.hasPrefix("~/") {
                url = home.appendingPathComponent(String(path.dropFirst(2)), isDirectory: true)
            } else if path.hasPrefix("/") {
                url = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                // Relative paths refer to Pi's working directory, which we don't know.
                return nil
            }
            let result = url.standardizedFileURL
            guard result.path != "/", result.path != home.standardizedFileURL.path else { return nil }
            return result
        }

        if let sessions = directory(environment["PI_CODING_AGENT_SESSION_DIR"]) { return sessions }
        let agent = directory(environment["PI_CODING_AGENT_DIR"]) ?? defaultAgent
        struct Settings: Decodable { let sessionDir: String? }
        if let data = try? Data(contentsOf: agent.appendingPathComponent("settings.json")),
           let settings = try? JSONDecoder().decode(Settings.self, from: data),
           let sessions = directory(settings.sessionDir) { return sessions }
        return agent.appendingPathComponent("sessions", isDirectory: true)
    }

    public func fetchDailyRecords() async throws -> [FileDailyRecord] {
        let files = try JSONLReader.findFiles(under: directory) { $0.pathExtension == "jsonl" }
        var records: [FileDailyRecord] = []
        for url in files {
            try ScanContext.checkCancellation()
            do {
                let meta = try ScanFileSnapshot.capture(at: url)
                if let hit = await cache.lookup(filePath: url.path, mtime: meta.mtime, size: meta.size) {
                    records += hit.records
                    continue
                }
                let details = try PiTranscript.read(url: url, provider: id)
                // A file being rewritten may have a valid header but no complete response yet.
                if details.isEmpty, let old = await cache.entry(forPath: url.path), !old.details.isEmpty {
                    throw ScanFailure.sourceChanged
                }
                let entry = FileCacheEntry(filePath: url.path, mtime: meta.mtime, size: meta.size,
                                           records: CodexProvider.dailyRecords(from: details, provider: id),
                                           details: details)
                if await cache.store(entry) {
                    ScanContext.current?.committedUnit()
                    records += entry.records
                    continue
                }
                try ScanContext.checkCancellation()
            } catch {
                try ScanContext.skipUnreadableFile(error)
            }
            records += await cache.entry(forPath: url.path)?.records ?? []
        }
        return records
    }
}

private struct PiTranscript {
    // Separate unpriced calls so the normal price lookup applies only to their tokens.
    private struct Key: Hashable {
        let date: String
        let model: String
        let hasAmount: Bool
    }

    private struct Sum {
        var tokens = TokenBreakdown()
        var last = Date.distantPast
        var timing = GenerationTiming()
        var amount = 0.0
        var parts: DollarBreakdown? = DollarBreakdown()
    }

    private var sums: [Key: Sum] = [:]
    private var sessionID: String?
    private var inheritedBefore: Date?
    private var name: String?
    private var prompt: String?
    private var folder: String?
    private var seen: Set<String> = []

    static func read(url: URL, provider: String) throws -> [FileDetailRecord] {
        var t = PiTranscript()
        try JSONLReader.forEachLine(at: url) { row in t.consume(row) }
        // An incomplete rewrite or an unrelated JSONL must not erase an earlier good read.
        guard let sessionID = t.sessionID else { throw ScanFailure.malformedData }
        let title = t.name ?? t.prompt ?? t.folder ?? ""
        return t.sums.map { key, sum in
            FileDetailRecord(provider: provider, date: key.date, sessionId: sessionID,
                             title: title, model: key.model, lastActivity: sum.last, tokens: sum.tokens,
                             nativeCost: key.hasAmount ? sum.amount : nil, timing: sum.timing,
                             nativeDollars: key.hasAmount ? sum.parts : nil)
        }.sorted { ($0.date, $0.model, $0.nativeCost ?? -1) < ($1.date, $1.model, $1.nativeCost ?? -1) }
    }

    // Follow Pi's getSessionStats / getUsageCostBreakdown. Count all branches in one
    // file (including compacted history), but never charge for a copy in a *new* file.
    private mutating func consume(_ row: [String: Any]) {
        guard let type = row["type"] as? String else { return }
        if type == "session", sessionID == nil {
            sessionID = Self.text(row["id"])
            folder = Self.text(row["cwd"]).map { ($0 as NSString).lastPathComponent }
            // /fork and /clone write a new header, keeping the original entry timestamps.
            // Do not follow the parent path from the file: it may be missing or untrusted.
            if Self.text(row["parentSession"]) != nil { inheritedBefore = Self.date(row["timestamp"]) }
            return
        }
        guard sessionID != nil else { return }
        if type == "session_info" {
            name = Self.text(row["name"]) // an empty name clears a previous rename
            return
        }

        let data: [String: Any]
        let auxiliary: Bool
        if type == "message", let message = row["message"] as? [String: Any], let role = message["role"] as? String {
            if role == "user" {
                if prompt == nil {
                    let blocks = message["content"] as? [[String: Any]]
                    let text = Self.text(message["content"]) ?? blocks?.lazy.compactMap { Self.text($0["text"]) }.first
                    prompt = text.map { String($0.prefix(60)) }
                }
                return
            }
            guard role == "assistant" || role == "toolResult" else { return }
            data = message
            auxiliary = role == "toolResult"
        } else if type == "usage" || type == "compaction" || type == "branch_summary" {
            data = row
            auxiliary = type != "usage"
        } else {
            return
        }
        guard let usage = data["usage"] as? [String: Any] else { return }
        guard let time = Self.date(row["timestamp"]) ?? Self.date(data["timestamp"]) else {
            ScanContext.current?.malformedLine()
            return
        }
        if let start = inheritedBefore {
            if time < start { return }
            // A programmatic clone may be created in the same millisecond that the
            // assistant entry was saved. Its request still began before the clone.
            if time == start, let request = Self.date(data["timestamp"]), request < start { return }
        }
        if let id = Self.text(row["id"]), !seen.insert(id).inserted { return }

        let tokens = Self.breakdown(usage)
        let cost = usage["cost"] as? [String: Any]
        let amount = Self.amount(cost)
        guard tokens.total > 0 || (amount ?? 0) > 0 else { return }
        // Tool and summary calls don't identify a model. Pi also groups these separately.
        let model = auxiliary ? PiProvider.auxiliaryGroup : Self.text(data["responseModel"]) ?? Self.text(data["model"]) ?? "unknown"
        let key = Key(date: DailyAggregator.dateString(for: time), model: model, hasAmount: amount != nil)
        var sum = sums[key] ?? Sum()
        sum.tokens.add(tokens)
        sum.last = max(time, sum.last)
        if type == "message", !auxiliary {
            sum.timing.add(output: tokens.output, millis: (data["durationMs"] as? NSNumber)?.intValue)
        }
        if let amount {
            sum.amount += amount
            if let parts = Self.parts(cost, total: amount) {
                sum.parts?.add(parts)
            } else {
                sum.parts = nil
            }
        }
        sums[key] = sum
    }

    private static func breakdown(_ u: [String: Any]) -> TokenBreakdown {
        func count(_ key: String) -> Int {
            guard let n = u[key] as? NSNumber, let value = UInt32(exactly: n) else { return 0 }
            return Int(value)
        }
        // Pi's input already excludes cache hits. 1h writes and reasoning are subsets.
        let writes = count("cacheWrite"), long = min(count("cacheWrite1h"), writes)
        let output = count("output")
        return TokenBreakdown(input: count("input"), output: output, cacheCreate5m: writes - long,
                              cacheCreate1h: long, cacheRead: count("cacheRead"),
                              reasoning: min(count("reasoning"), output))
    }

    private static func amount(_ cost: [String: Any]?) -> Double? {
        guard let cost, let total = (cost["total"] as? NSNumber)?.doubleValue, total.isFinite, total >= 0,
              total > 0 || cost["totalFromProvider"] as? Bool == true else { return nil }
        return total
    }

    private static func parts(_ cost: [String: Any]?, total: Double) -> DollarBreakdown? {
        guard let cost, let input = cost["input"] as? Double, let output = cost["output"] as? Double,
              let read = cost["cacheRead"] as? Double, let write = cost["cacheWrite"] as? Double,
              min(input, output, read, write) >= 0 else { return nil }
        let parts = DollarBreakdown(input: input, output: output, cacheRead: read, cacheWrite: write)
        // Pi may report an actual bill alongside *catalog* component prices.
        return abs(parts.total - total) < 1e-9 ? parts : nil
    }

    private static func text(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func date(_ raw: Any?) -> Date? {
        if let iso = raw as? String { return ISODateParser.parse(iso) }
        guard let ms = (raw as? NSNumber)?.doubleValue, ms > 0, ms < 253_402_300_800_000 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }
}
