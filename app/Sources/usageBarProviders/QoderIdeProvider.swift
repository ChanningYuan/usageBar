import Foundation
import SQLite3
import usageBarCore

/// Shared read-only SQLite contract: bounded lock waits, coherent snapshots and true cancellation.
/// Errors intentionally expose only categories, never SQL rows or personal paths.
///
/// ⚠️ 读的都是别家 App 的库，多为 WAL 模式：普通只读要靠宿主 App 运行时留下的 `-shm` 才打得开，
/// App 一关 `-shm` 没了，第一次读就报「unable to open database file」（千问办公 10-16、Qoder IDE 10-19 实测；
/// 0.3.47 把这当成空库，Qoder IDE 一关主列表就被清成 0）。所以先按普通只读开（App 开着时能看到 WAL 里
/// 最新的写入），打不开再按 `immutable=1` 读文件现状——App 关着时库不会再变，读出来就是完整的，也不会在别人的库旁边留文件。
enum UsageSQLite {
    static func sourceExists(path: String) throws -> Bool {
        try ScanContext.checkCancellation()
        do {
            _ = try FileManager.default.attributesOfItem(atPath: path)
            return true
        } catch {
            let category = ScanFailure.classify(error)
            if category == .sourceMissing { return false }
            ScanContext.current?.recordFailure(category)
            throw category
        }
    }

    struct Snapshot: Equatable {
        let database: ScanFileSnapshot
        let wal: ScanFileSnapshot?

        var mtime: Date { max(database.mtime, wal?.mtime ?? .distantPast) }
        var size: Int { database.size + (wal?.size ?? 0) }

        static func capture(path: String) throws -> Snapshot {
            let database = try ScanFileSnapshot.capture(at: URL(fileURLWithPath: path))
            let walPath = path + "-wal"
            let wal = FileManager.default.fileExists(atPath: walPath)
                ? try ScanFileSnapshot.capture(at: URL(fileURLWithPath: walPath)) : nil
            return Snapshot(database: database, wal: wal)
        }

        func verifyUnchanged(path: String) throws {
            guard self == (try Self.capture(path: path)) else {
                ScanContext.current?.recordFailure(.sourceChanged)
                throw ScanFailure.sourceChanged
            }
        }
    }

    private final class ProgressState {
        let context = ScanContext.current
        var cancelled: Bool { Task.isCancelled || context?.isCancellationRequested == true }
    }

    static func read<T>(path: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        try ScanContext.checkCancellation()
        ScanContext.current?.setStage(.reading)
        let database = try open(path: path)
        defer { sqlite3_close(database) }
        let progress = ProgressState()
        let pointer = Unmanaged.passRetained(progress).toOpaque()
        defer {
            sqlite3_progress_handler(database, 0, nil, nil)
            Unmanaged<ProgressState>.fromOpaque(pointer).release()
        }
        sqlite3_progress_handler(database, 1_000, { opaque in
            guard let opaque else { return 0 }
            return Unmanaged<ProgressState>.fromOpaque(opaque).takeUnretainedValue().cancelled ? 1 : 0
        }, pointer)
        try execute("BEGIN", database: database)
        do {
            let result = try body(database)
            try ScanContext.checkCancellation()
            try execute("COMMIT", database: database)
            return result
        } catch {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    /// 先普通只读，宿主 App 关着（`-shm` 没了）才退到 `immutable=1`。只在「打不开」时退：
    /// 被别人锁住（BUSY）说明 App 正在写，这时按快照读会读到写了一半的库。
    private static func open(path: String) throws -> OpaquePointer {
        var code = SQLITE_CANTOPEN
        for immutable in [false, true] {
            var handle: OpaquePointer?
            code = sqlite3_open_v2(uri(path: path, immutable: immutable), &handle,
                                   SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
            guard code == SQLITE_OK, let database = handle else {
                if let handle { sqlite3_close(handle) }
                if code & 0xff == SQLITE_CANTOPEN { continue }
                break
            }
            // Do not wait indefinitely on an exclusive writer; the user can retry this tool.
            sqlite3_busy_timeout(database, 250)
            // 打开是惰性的，第一次读才真正碰文件
            code = sqlite3_exec(database, "SELECT count(*) FROM sqlite_master", nil, nil, nil)
            if code == SQLITE_OK { return database }
            sqlite3_close(database)
            if code & 0xff != SQLITE_CANTOPEN { break }
        }
        try ScanContext.checkCancellation()
        throw failure(code)
    }

    /// SQLite URI 里 `?` `#` `%` 有特殊含义，路径里出现要转义（空格等其他字符 SQLite 原样接受）
    static func uri(path: String, immutable: Bool) -> String {
        let escaped = path.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3f")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(escaped)?mode=ro" + (immutable ? "&immutable=1" : "")
    }

    static func prepare(_ sql: String, database: OpaquePointer) throws -> OpaquePointer {
        try ScanContext.checkCancellation()
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            try ScanContext.checkCancellation()
            throw failure(code)
        }
        return statement
    }

    static func next(_ statement: OpaquePointer) throws -> Bool {
        try ScanContext.checkCancellation()
        let code = sqlite3_step(statement)
        try ScanContext.checkCancellation()
        if code == SQLITE_ROW { return true }
        if code == SQLITE_DONE { return false }
        throw failure(code)
    }

    private static func execute(_ sql: String, database: OpaquePointer) throws {
        let code = sqlite3_exec(database, sql, nil, nil, nil)
        try ScanContext.checkCancellation()
        guard code == SQLITE_OK else { throw failure(code) }
    }

    private static func failure(_ code: Int32) -> ScanFailure {
        let category: ScanFailure
        switch code & 0xff {
        case SQLITE_PERM, SQLITE_AUTH: category = .permissionDenied
        case SQLITE_CORRUPT, SQLITE_NOTADB: category = .malformedData
        case SQLITE_ERROR, SQLITE_SCHEMA: category = .unsupportedFormat
        default: category = .databaseUnavailable
        }
        ScanContext.current?.recordFailure(category)
        return category
    }
}

/// Qoder IDE provider(SharedClientCache SQLite 版)
///
/// 数据源:`~/Library/Application Support/Qoder/SharedClientCache/cache/db/local.db`
///   - 表:`chat_message`
///   - 关键字段:`role` / `token_info`(JSON) / `model_info`(JSON) / `gmt_create`(unix ms)
///
/// token_info JSON schema(OpenAI 兼容 3 列):
/// ```json
/// {"prompt_tokens": 39005, "completion_tokens": 67, "cached_tokens": 37485, "max_input_tokens": 200000}
/// ```
///
/// 映射到 Anthropic 4 列(跟 Qoder CLI 保持一致):
///   - `input` = `prompt_tokens - cached_tokens`
///   - `cache_read` = `cached_tokens`
///   - `cache_creation` = 0(Qoder 协议不暴露此列)
///   - `output` = `completion_tokens`
///
/// 实测覆盖率(2026-05-28 本机):877 条 assistant 消息,676 条(77%)含完整 token_info,
/// 时间跨度 2025-12-18 ~ 2026-05-25。剩余 23% 是 chat 被中断 / error 的行,token_info 为空,直接 skip。
///
/// 注意:Go binary 给 IDE Electron 的 stream-json 通道里 token 4 列值是 0,
/// 但 IDE 端 chat panel 右上角能显示 token 数 —— 它走的是另一条水路:
/// IDE 直接把 token 写进这个 SharedClientCache 持久化层,跟 stream-json 通道相互独立。
///
/// 数据源发现路径参考公开项目 https://github.com/juliantanx/aiusage
/// (声明 `chat_message` 表含 token),实测本机 db 验证成立。
public struct QoderIdeProvider: UsageProvider {
    public let id = "qoder-ide"
    public let displayName = "Qoder IDE"
    public let iconSymbol = "wand.and.stars"
    public let brandColor = "#0E5F7A"
    public var family: String? { "qoder" }

    private var dbPath: String {
        let home = UsageRuntime.sourceHomeDirectory
        return home
            .appendingPathComponent("Library/Application Support/Qoder/SharedClientCache/cache/db/local.db")
            .path
    }

    public init() {}

    public func fetchDailyRecords() async throws -> [FileDailyRecord] {
        try ScanContext.checkCancellation()
        let path = dbPath
        // SQLite WAL 模式下,新写入先进 db-wal,主 db 文件 mtime 不更新直到 checkpoint。
        // 必须合并 db + db-wal 两个文件做 cache key,否则 IDE 写新消息 usageBar 看不到。
        // 实测 bug:2026-05-28 用户在 Qoder IDE 发消息后,db mtime 仍是 5/27,wal mtime 才是 5/28。
        guard try UsageSQLite.sourceExists(path: path) else { return [] }
        let meta = try UsageSQLite.Snapshot.capture(path: path)

        let records: [FileDailyRecord]
        // 命中但是空的：0.3.47 及以前 IDE 关着时库打不开、存了一条空记录，库没再变过就一直命中它、主列表恒 0
        // （v0.3.48 发版自检时发现）。空库重读一次很便宜，空就别信缓存。
        if let entry = await FileMtimeCache.shared.lookup(filePath: path, mtime: meta.mtime, size: meta.size),
           !entry.records.isEmpty {
            records = entry.records
        } else {
            records = try parseDB(path: path)
        }
        let details = try await QoderIdeDetailScanner.shared.allDetails()
        try meta.verifyUnchanged(path: path)
        var entries = [FileCacheEntry(filePath: path, mtime: meta.mtime, size: meta.size, records: records)]
        entries.append(FileCacheEntry(
            filePath: "usagebar://detail-ledger/qoder-ide", mtime: Date(), size: details.count,
            records: [], details: details))
        try ScanContext.checkCancellation()
        guard await FileMtimeCache.shared.storeBatch(entries) else {
            try ScanContext.checkCancellation()
            throw ScanFailure.readFailed
        }
        return records
    }

    /// 用系统 SQLite3 库只读读取(macOS 自带,无需链接配置);IDE 关着时退到快照方式,见 `UsageSQLite`。
    /// 打不开照常抛出:账本里上次的数原样保留,不再存成空(0.3.47 存空 → 主列表清 0、详情页还有数)。
    private func parseDB(path: String) throws -> [FileDailyRecord] {
        try UsageSQLite.read(path: path) { db in
        let sql = """
        SELECT gmt_create, token_info
          FROM chat_message
         WHERE role='assistant'
           AND token_info IS NOT NULL
           AND token_info != ''
        """
        let stmt = try UsageSQLite.prepare(sql, database: db)
        defer { sqlite3_finalize(stmt) }

        var dailyTotals: [String: Int] = [:]
        var dailyCached: [String: Int] = [:]
        while try UsageSQLite.next(stmt) {
            let gmtMs = sqlite3_column_int64(stmt, 0)
            guard let cStr = sqlite3_column_text(stmt, 1) else { continue }
            let tokenInfoStr = String(cString: cStr)

            guard let parsed = parseTokenInfoTotal(tokenInfoStr) else { continue }
            if parsed.total == 0 { continue }

            // gmt_create 是 unix ms
            let date = DailyAggregator.dateString(for: Date(timeIntervalSince1970: TimeInterval(gmtMs) / 1000.0))
            dailyTotals[date, default: 0] += parsed.total
            dailyCached[date, default: 0] += parsed.cached   // 浅色：cached_tokens（prompt 子集）
        }

        return dailyTotals.map { (date, token) in
            FileDailyRecord(provider: id, date: date, token: token, cachedToken: dailyCached[date] ?? 0)
        }
        }
    }

    /// 解析 token_info JSON,返回 Anthropic 4 列等价总和(= prompt + completion,因为 cached 已含在 prompt 里)。
    /// 容错:个别行 model_info JSON malformed,但 token_info 实测都规范;仍做防御。
    private func parseTokenInfoTotal(_ jsonStr: String) -> (total: Int, cached: Int)? {
        guard let data = jsonStr.data(using: .utf8) else { return nil }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let prompt = (obj["prompt_tokens"] as? Int) ?? 0
        let completion = (obj["completion_tokens"] as? Int) ?? 0
        let cached = (obj["cached_tokens"] as? Int) ?? 0

        // Anthropic 4 列等价(cached 已含在 prompt 里,聚合 total 时抵消):
        //   input            = prompt - cached
        //   cache_creation   = 0
        //   cache_read       = cached          ← 浅色（命中读取，prompt 子集）
        //   output           = completion
        //   total            = (prompt - cached) + 0 + cached + completion = prompt + completion
        return (prompt + completion, cached)
    }

}
