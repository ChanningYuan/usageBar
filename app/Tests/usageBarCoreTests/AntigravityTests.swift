import SQLite3
import XCTest
import usageBarCore
@testable import usageBarProviders

/// v0.3.51：反重力（Antigravity）。每个用量用例都真跑一次刷新，核对主列表 = 明细。
final class AntigravityTests: XCTestCase {
    private var home: URL!
    private let now = 1_780_000_000

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    // MARK: - 夹具（手写 protobuf 编码）

    private func varint(_ v: UInt64) -> Data {
        var v = v, d = Data()
        while v > 0x7F { d.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        d.append(UInt8(v))
        return d
    }
    private func f(_ n: Int, _ v: Int) -> Data { varint(UInt64(n << 3)) + varint(UInt64(v)) }
    private func f(_ n: Int, _ d: Data) -> Data { varint(UInt64(n << 3 | 2)) + varint(UInt64(d.count)) + d }
    private func f(_ n: Int, _ s: String) -> Data { f(n, Data(s.utf8)) }

    /// 默认：未缓存输入 1132、输出合计 340、缓存读 16000、思考 40、正文 300
    private func generation(model: String? = "gemini-3.8-flash", label: String? = nil, response: String? = "r1",
                            time: Int? = nil, text: Int = 300) -> Data {
        var usage = f(1, 1132) + f(2, 1132) + f(3, text + 40) + f(5, 16000) + f(9, 40) + f(10, text)
        if let response { usage += f(11, response) }
        var chat = f(4, usage)
        if let time { chat += f(9, f(4, f(1, time) + f(2, 500_000_000))) }
        if let model { chat += f(19, model) }
        if let label { chat += f(21, label) }
        return f(1, chat)
    }

    private func db(_ root: String = "antigravity", _ id: String = "c1", generations: [Data], steps: [Data] = [],
                    meta: Data? = nil, historyTable: Bool = true) throws {
        let dir = home.appendingPathComponent(".gemini/\(root)/conversations")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("\(id).db").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        func run(_ sql: String, _ blob: Data? = nil) {
            var s: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &s, nil), SQLITE_OK, sql)
            if let blob {
                _ = blob.withUnsafeBytes {
                    sqlite3_bind_blob(s, 1, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            }
            XCTAssertEqual(sqlite3_step(s), SQLITE_DONE)
            sqlite3_finalize(s)
        }
        run("CREATE TABLE steps (idx INTEGER, step_type INTEGER, metadata BLOB)")
        if historyTable { run("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)") }
        for (i, g) in generations.enumerated() { run("INSERT INTO gen_metadata VALUES (\(i), ?1)", g) }
        for (i, s) in steps.enumerated() { run("INSERT INTO steps VALUES (\(i), 15, ?1)", s) }
        if let meta {
            run("CREATE TABLE trajectory_metadata_blob (id TEXT, data BLOB)")
            run("INSERT INTO trajectory_metadata_blob VALUES ('main', ?1)", meta)
        }
    }

    private func transcript(_ lines: [String], root: String = "antigravity", _ id: String = "c1") throws {
        let dir = home.appendingPathComponent(".gemini/\(root)/brain/\(id)/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: dir.appendingPathComponent("transcript.jsonl"))
    }

    private func refresh(_ cache: FileMtimeCache = FileMtimeCache()) async throws -> [FileDetailRecord] {
        _ = try await AntigravityProvider(home: home, cache: cache).fetchDailyRecords()
        let details = await cache.details(forProvider: "antigravity")
        let list = await cache.allEntries().flatMap(\.records).reduce(0) { $0 + $1.token }
        XCTAssertEqual(list, details.reduce(0) { $0 + $1.tokens.total }, "主列表必须等于明细")
        return details
    }

    // MARK: - 用量

    func testTokensModelTimeAndWorkspace() async throws {
        let meta = f(1, f(1, "file:///Users/me/my%20app")) + f(2, f(1, now))
        try db(generations: [generation(time: now + 60)], meta: meta)
        let d = try await refresh()
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d[0].tokens, TokenBreakdown(input: 1132, output: 340, cacheRead: 16000, reasoning: 40))
        XCTAssertEqual(d[0].model, "gemini-3.8-flash")
        XCTAssertEqual(d[0].title, "my app")
        XCTAssertEqual(d[0].lastActivity.timeIntervalSince1970, Double(now) + 60.5, accuracy: 0.001)
    }

    func testSameConversationInTwoPlacesCountsOnce() async throws {
        try db("antigravity", generations: [generation(response: "r1", time: now)])
        try db("antigravity-cli", generations: [generation(response: "r1", time: now), generation(response: "r2", time: now)])
        let d = try await refresh()
        XCTAssertEqual(d.reduce(0) { $0 + $1.tokens.total }, 17472 * 2)
    }

    func testCallsWithoutResponseIdAreNotCollapsedWithinOneDatabase() async throws {
        let g = generation(response: nil, time: now)
        try db("antigravity", generations: [g, g])
        try db("antigravity-cli", generations: [g, g])
        let d = try await refresh()
        XCTAssertEqual(d.reduce(0) { $0 + $1.tokens.total }, 17472 * 2)
    }

    /// 新版库的调用行不带时间：按应答 id、序号到步骤表找；都没有才用对话创建时间
    func testTimesFromStepsThenConversationStart() async throws {
        let day = 86_400
        try db(generations: [generation(response: "a"), generation(response: nil), generation(response: "z")],
               steps: [f(1, f(1, now + day)) + f(9, f(11, "a")), f(1, f(1, now + 2 * day)) + f(20, f(3, 1))],
               meta: f(2, f(1, now)))
        let d = try await refresh()
        XCTAssertEqual(d.map(\.date), [0, 1, 2].map {
            DailyAggregator.dateString(for: Date(timeIntervalSince1970: Double(now + $0 * day)))
        })
    }

    func testMissingModelIsRecoveredOnlyWithEvidence() async throws {
        try db(generations: [
            generation(model: "gemini-3.8-flash", label: "Flash", response: "1", time: now),
            generation(model: "gemini-default", label: "Flash", response: "2", time: now),
            generation(model: nil, label: "Gemini 3.5 Flash (High)", response: "3", time: now),
            generation(model: nil, response: "4", time: now),
        ])
        let d = try await refresh()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: d.map { ($0.model, $0.tokens.total / 17472) }),
                       ["gemini-3.8-flash": 2, "gemini-3.5-flash-high": 1, "unknown": 1])
    }

    func testOnlyModelInConversationCoversUnnamedCalls() async throws {
        try db(generations: [generation(response: "1", time: now), generation(model: nil, response: "2", time: now)])
        let d = try await refresh()
        XCTAssertEqual(d.map(\.model), ["gemini-3.8-flash"])
    }

    func testTranscriptGivesTitleAndIsTheFallbackForUsage() async throws {
        let input = #"{"step_index":0,"type":"USER_INPUT","created_at":"2026-12-07T04:00:00Z","content":"<USER_REQUEST>\n修登录页\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"}"#
        func reply(_ out: Int) -> String {
            #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-07T04:00:05Z","model":"gemini-3.8-flash","input_tokens":10,"output_tokens":\#(out),"thinking_output_tokens":2,"cache_read_tokens":100}"#
        }
        try db(id: "c1")
        try transcript([input, reply(3), reply(5)], "c1")
        try db("antigravity", "c2", generations: [generation(time: now)])
        try transcript([input, reply(5)], "c2")
        let d = try await refresh()
        XCTAssertEqual(d.first { $0.sessionId == "c1" }?.tokens, TokenBreakdown(input: 10, output: 5, cacheRead: 100, reasoning: 2))
        XCTAssertEqual(d.first { $0.sessionId == "c2" }?.tokens.total, 17472, "库里有用量就不再加文字记录里的")
        XCTAssertEqual(Set(d.map(\.title)), ["修登录页"])
    }

    // MARK: - 标题

    private func sql(_ root: String, _ statements: String...) throws {
        let dir = home.appendingPathComponent(".gemini/\(root)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("conversation_summaries.db").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        for s in statements { XCTAssertEqual(sqlite3_exec(handle, s, nil, nil, nil), SQLITE_OK, s) }
    }
    private let table = "CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, preview TEXT)"
    private let input = #"{"step_index":0,"type":"USER_INPUT","content":"第一句话"}"#

    /// 原标题优先于第一句话；改名只动标题库，账本命中时也要跟着变，数字不变
    func testOriginalTitleAndRenameWithoutConversationChange() async throws {
        let cache = FileMtimeCache()
        try db(generations: [generation(time: now)])
        try transcript([input])
        let untitled = try await refresh(cache)
        XCTAssertEqual(untitled.map(\.title), ["第一句话"])

        try sql("antigravity", table, "INSERT INTO conversation_summaries VALUES ('c1', '修复\n 登录页', 'x')")
        let titled = try await refresh(cache)
        XCTAssertEqual(titled.map(\.title), ["修复 登录页"])
        try sql("antigravity", "UPDATE conversation_summaries SET title = '新名字'")
        let renamed = try await refresh(cache)
        XCTAssertEqual(renamed.map(\.title), ["新名字"])
        XCTAssertEqual(renamed.map(\.tokens), untitled.map(\.tokens))

        try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini/antigravity/conversation_summaries.db"))
        let kept = try await refresh(cache)
        XCTAssertEqual(kept.map(\.title), ["新名字"], "标题库没了，保留上次的标题")
    }

    /// 命令行的元数据文件只补标题库里没有的；都没有标题时：第一句话 → 列表预览
    func testTitleFallbackOrder() async throws {
        for id in ["a", "b", "c", "d"] { try db("antigravity-cli", id, generations: [generation(time: now)]) }
        try sql("antigravity-cli", table,
                "INSERT INTO conversation_summaries VALUES ('a', '库里的', NULL), ('b', '', '预览b'), ('c', NULL, '预览c'), ('d', ' ', '预览d')")
        let dir = home.appendingPathComponent(".gemini/antigravity-cli/cache")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"conversations":{"a":{"summary":{"Title":"缓存a"}},"b":{"summary":{"Title":"缓存b"}},"c":{"summary":null}}}"#.utf8)
            .write(to: dir.appendingPathComponent("conversation_metadata.json"))
        try transcript([input], root: "antigravity-cli", "d")
        let d = try await refresh()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: d.map { ($0.sessionId, $0.title) }),
                       ["a": "库里的", "b": "缓存b", "c": "预览c", "d": "第一句话"])
    }

    /// 标题库坏了 / 换了结构：用量照常，也不把反重力标成「读不到」
    func testBrokenTitleStoresDoNotAffectUsage() async throws {
        try db(generations: [generation(time: now)])
        try sql("antigravity", "CREATE TABLE conversation_summaries (other TEXT)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/antigravity-cli/cache"), withIntermediateDirectories: true)
        try Data(String(repeating: "not a database ", count: 80).utf8)
            .write(to: home.appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db"))
        try Data("{".utf8).write(to: home.appendingPathComponent(".gemini/antigravity-cli/cache/conversation_metadata.json"))
        let context = ScanContext(providerID: "antigravity")
        let d = try await ScanContext.$current.withValue(context) { try await refresh() }
        XCTAssertEqual(d.count, 1)
        XCTAssertNil(context.snapshot().failure)
        XCTAssertEqual(context.snapshot().warnings, [])
    }

    private func db(id: String) throws { try db("antigravity", id, generations: [], historyTable: false) }

    func testSecondRefreshHitsLedgerAndDeletedConversationIsKept() async throws {
        let cache = FileMtimeCache()
        try db(generations: [generation(time: now)])
        let first = try await refresh(cache)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".gemini"))
        let second = try await refresh(cache)
        XCTAssertEqual(first, second)
    }

    func testBrokenDatabaseDoesNotStopTheOthers() async throws {
        try db(generations: [generation(time: now)])
        try Data("not a database, long enough to look like a file header........................................".utf8)
            .write(to: home.appendingPathComponent(".gemini/antigravity/conversations/bad.db"))
        let d = try await refresh()
        XCTAssertEqual(d.count, 1)
    }

    func testGarbageProtobufNeverCrashes() {
        var rng = SystemRandomNumberGenerator()
        let good = generation(time: now)
        for i in 0..<3000 {
            var d = good
            for _ in 0...(i % 5) { d[Int.random(in: 0..<d.count, using: &rng)] = .random(in: 0...255, using: &rng) }
            _ = AntigravityDB.call(from: d.prefix(Int.random(in: 0...d.count, using: &rng)), index: 0)
        }
    }

    // MARK: - 额度

    private let reply = #"""
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
     {"name":"Gemini Models","buckets":[
       {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.86,"reset_time":"2026-12-30T18:40:27Z"},
       {"id":"gemini-5h","window":"5h","remaining_fraction":0.25,"reset_time":"1970-01-01T00:00:00Z"}]},
     {"name":"Claude and GPT models","buckets":[
       {"id":"3p-weekly","window":"weekly","remaining_fraction":1},
       {"id":"3p-5h","window":"5h","disabled":true,"remaining_fraction":0}]}]}}}
    """#

    func testQuotaParsing() {
        let snap = AntigravityRateLimitReader.snapshot(output: "notice\n" + reply, now: Date())
        XCTAssertNil(snap.error)
        XCTAssertEqual(snap.windows.map(\.label), ["Gemini 5h", "Gemini 7d", "Claude/GPT 7d"])
        XCTAssertEqual(snap.windows.map { Int($0.usedPercent.rounded()) }, [75, 14, 0])
        XCTAssertNil(snap.windows[0].resetsAt)
        XCTAssertNotNil(snap.windows[1].resetsAt)
        func error(_ s: String) -> RateLimitError? { AntigravityRateLimitReader.snapshot(output: s, now: Date()).error }
        XCTAssertEqual(error("Select login method:"), .notLoggedIn)
        XCTAssertEqual(error(#"{"groups":[]}"#), .noQuotaData)
        XCTAssertEqual(error("boom"), .network)
    }

    func testVersionGate() {
        for (text, ok) in [("1.5.21", false), ("agy 1.5.22", true), ("1.6.0", true), ("2.0.0", true), ("0.9.99", false), ("?", false)] {
            XCTAssertEqual(AntigravityRateLimitReader.isSupported(version: text), ok, text)
        }
    }

    private func fakeAgy(version: String, body: String) throws -> String {
        let url = home.appendingPathComponent("agy")
        let script = "#!/bin/sh\nif [ \"$1\" = --version ]; then echo \(version); exit 0; fi\ntouch \"\(home.path)/ran\"\n\(body)\n"
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    /// 真起一个假的 agy：老版本绝不能执行 `usage`；新版本拿到结果；打不开浏览器；卡住会超时
    func testRunningAgy() throws {
        let ran = home.appendingPathComponent("ran").path
        let old = AntigravityRateLimitReader(binaries: [try fakeAgy(version: "1.5.21", body: "exit 0")], timeout: 5)
        XCTAssertEqual(old.readBlocking(now: Date()).error, .versionTooOld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))

        let body = "[ \"$1 $2\" = 'usage --json' ] || exit 9\nopen https://example.invalid && exit 8\n[ \"$AGY_CLI_DISABLE_AUTO_UPDATE\" = true ] || exit 7\ncat <<'J'\n\(reply)\nJ"
        let new = AntigravityRateLimitReader(binaries: ["/nonexistent/agy", try fakeAgy(version: "1.5.22", body: body)], timeout: 5)
        XCTAssertEqual(new.readBlocking(now: Date()).windows.count, 3)

        let stuck = AntigravityRateLimitReader(binaries: [try fakeAgy(version: "1.5.22", body: "exec sleep 30")], timeout: 1)
        XCTAssertEqual(stuck.readBlocking(now: Date()).error, .network)
        XCTAssertEqual(AntigravityRateLimitReader(binaries: [], timeout: 1).readBlocking(now: Date()).error, .binaryNotFound)
    }
}
