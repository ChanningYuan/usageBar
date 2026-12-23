import XCTest
import usageBarCore
@testable import usageBarProviders

/// v0.3.51：DeepSeek Harness（dsh）。每个用例都真跑一次刷新，核对主列表 = 明细。
final class DshTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("dsh-\(UUID().uuidString)/.dsh")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home.deletingLastPathComponent())
    }

    // MARK: - 夹具

    private let t0 = 1_780_000_000_000   // 毫秒

    private func usage(_ i: Int, _ o: Int, _ r: Int, _ w: Int, reasoning: Int = 0) -> String {
        #"{"inputTokens":\#(i),"outputTokens":\#(o),"cacheReadTokens":\#(r),"cacheWriteTokens":\#(w),"reasoningTokens":\#(reasoning)}"#
    }
    private func header(_ id: String, version: Int, extra: String = "") -> String {
        #"{"type":"session","version":\#(version),"id":"\#(id)","createdAt":\#(t0),"cwd":"/work/demo"\#(extra)}"#
    }
    private func row(_ type: String, seq: Int, at ms: Int? = nil, _ data: String) -> String {
        #"{"type":"\#(type)","seq":\#(seq),"time":\#(t0 + (ms ?? seq * 1000)),"data":\#(data)}"#
    }
    private func route(_ seq: Int, _ model: String = "deepseek-v4-pro") -> String {
        row("request/header", seq: seq, #"{"header":{"config":{"provider":"p","model":"\#(model)"}},"reason":"initial"}"#)
    }
    private func start(_ seq: Int, turn: Int = 1, step: Int = 0) -> String {
        row("step/start", seq: seq, #"{"turn":\#(turn),"step":\#(step)}"#)
    }
    private func message(_ seq: Int, turn: Int = 1, step: Int = 0, _ usage: String, source: String = "{}") -> String {
        row("assistant/message", seq: seq,
            #"{"turn":\#(turn),"step":\#(step),"message":{"id":"m\#(seq)","source":\#(source)},"stream":[],"usage":\#(usage)}"#)
    }
    private let inherited = #"{"inherited":true}"#

    private func frame(_ text: String, truncate: Bool = false) -> Data {
        let content = Data(text.utf8)
        var d = Data([0x28, 0xB5, 0x2F, 0xFD, 0xA0])
        withUnsafeBytes(of: UInt32(content.count).littleEndian) { d.append(contentsOf: $0) }
        let h = UInt32(content.count) << 3 | 1
        d.append(contentsOf: [UInt8(h & 0xFF), UInt8(h >> 8 & 0xFF), UInt8(h >> 16 & 0xFF)])
        d.append(truncate ? content.prefix(content.count / 2) : content)
        return d
    }

    /// 像 dsh 那样：文件头一帧，之后每批一帧
    @discardableResult
    private func write(_ id: String, file: String = "session.v4.jsonl.zstd", _ lines: [String],
                       tornTail: String? = nil) throws -> URL {
        let dir = home.appendingPathComponent("sessions/--work-demo--/\(id)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(file)
        if file.hasSuffix(".zstd") {
            var data = lines.reduce(into: Data()) { $0.append(frame($1 + "\n")) }
            if let tornTail { data.append(frame(tornTail + "\n", truncate: true)) }
            try data.write(to: url)
        } else {
            try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url)
        }
        return url
    }

    private func refresh(_ cache: FileMtimeCache = FileMtimeCache()) async throws -> [FileDetailRecord] {
        let returned = try await DshProvider(dshHome: home, cache: cache).fetchDailyRecords()
        let details = await cache.details(forProvider: "dsh")
        let list = await cache.allEntries().flatMap(\.records).reduce(0) { $0 + $1.token }
        XCTAssertEqual(list, details.reduce(0) { $0 + $1.tokens.total }, "主列表必须等于明细")
        XCTAssertEqual(list, returned.reduce(0) { $0 + $1.token })
        return details
    }

    private func sum(_ d: [FileDetailRecord]) -> TokenBreakdown { d.reduce(into: .init()) { $0.add($1.tokens) } }

    // MARK: - 用例

    func testReadsCurrentCompressedLogWithTitleModelAndSpeed() async throws {
        try write("a", [
            header("a", version: 4, extra: #","isSeeded":false"#),
            row("user/message", seq: 0, #"{"source":{"kind":"user"},"content":[{"type":"text","text":"改一下首页"}]}"#),
            route(1), start(2), message(6, usage(100, 40, 1000, 5, reasoning: 30)),
            row("session/title", seq: 7, #"{"title":"首页改版","messageSeqs":[0],"source":{"kind":"provider"}}"#),
        ])
        let d = try await refresh()
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d[0].tokens, TokenBreakdown(input: 100, output: 40, cacheCreate5m: 5, cacheRead: 1000, reasoning: 30))
        XCTAssertEqual(d[0].tokens.total, 1145, "思考已含在输出里，不重复加")
        XCTAssertEqual(d[0].title, "首页改版")
        XCTAssertEqual(d[0].model, "deepseek-v4-pro")
        XCTAssertEqual(d[0].timing, GenerationTiming(output: 40, millis: 4000))
    }

    /// dsh 升级格式时旧文件原样留着：只算最新一代；升级前后账本里也只有一条
    func testOnlyNewestGenerationCountsAndUpgradeReplacesTheLedgerEntry() async throws {
        let cache = FileMtimeCache()
        try write("a", file: "session.jsonl.zstd", [header("a", version: 0), message(1, usage(10, 1, 0, 0))])
        let old = try await refresh(cache)
        XCTAssertEqual(sum(old).total, 11)
        try write("a", file: "session.v3.jsonl.zstd", [header("a", version: 3), message(1, usage(10, 1, 0, 0))])
        try write("a", file: "session.v10.jsonl.zstd", [
            header("a", version: 10), message(1, usage(10, 1, 0, 0)), message(2, turn: 2, usage(20, 2, 0, 0)),
        ])
        let new = try await refresh(cache)
        XCTAssertEqual(sum(new).total, 33)
        let count = await cache.count()
        XCTAssertEqual(count, 1)
    }

    func testFileNames() {
        XCTAssertEqual(DshSessionFiles.generation(fileName: "session.jsonl"), 0)
        XCTAssertEqual(DshSessionFiles.generation(fileName: "session.jsonl.zstd"), 0)
        XCTAssertEqual(DshSessionFiles.generation(fileName: "session.v4.jsonl"), 4)
        XCTAssertEqual(DshSessionFiles.generation(fileName: "session.v12.jsonl.zstd"), 12)
        for other in ["session.v4.jsonl.zstd.tmp", "session.lock", "session.vx.jsonl", "other.jsonl", "session.v4jsonl"] {
            XCTAssertNil(DshSessionFiles.generation(fileName: other), other)
        }
    }

    func testRetryCountsBothButAnUpdateOfTheSameAttemptReplaces() async throws {
        let attempt = #"{"turn":1,"step":0,"stream":[{"type":"chunk","time":1,"chunk":{"type":"usage","usage":\#(usage(7, 0, 0, 0))}},{"type":"chunk","time":2,"chunk":{"type":"usage","usage":\#(usage(50, 5, 0, 0))}}]}"#
        try write("a", [
            header("a", version: 4), route(0), start(1),
            row("assistant/attempt", seq: 2, attempt),
            row("llm/retry-started", seq: 10, #"{"retryId":"r","turn":1,"step":0,"retry":1}"#),
            message(12, usage(60, 6, 0, 0)), message(13, usage(61, 6, 0, 0)),
        ])
        let d = try await refresh()
        XCTAssertEqual(sum(d).total, 55 + 67, "重试前后各算一次；同一次请求的两条只留后一条")
        XCTAssertEqual(d[0].timing?.millis, 1000 + 3000, "重试后从重试开始计时")
    }

    func testNewFormatForkDropsEverythingBeforeTheLastInheritedMarker() async throws {
        let parent = [route(0), start(1), message(2, usage(100, 10, 0, 0))]
        try write("p", [header("p", version: 4)] + parent)
        try write("c", [header("c", version: 4, extra: #","isSeeded":true"#)] + parent + [
            row("session/end-seed", seq: 3, inherited),
            row("session/end-seed", seq: 4, "{}"),              // 普通恢复标记，不清
            start(5, turn: 2), message(6, turn: 2, usage(3, 1, 0, 0)),
            row("session/end-seed", seq: 7, "{}"),
        ])
        let d = try await refresh()
        XCTAssertEqual(sum(d.filter { $0.sessionId == "c" }).total, 4)
        XCTAssertEqual(sum(d).total, 114)
        XCTAssertEqual(d.first { $0.sessionId == "c" }?.model, "deepseek-v4-pro", "继承来的当前模型仍然有效")
    }

    func testOldFormatForks() async throws {
        try write("seeded", file: "session.jsonl", [
            header("seeded", version: 0, extra: #","parentSession":"p","seedLength":3"#),
            message(2, usage(100, 10, 0, 0)), message(3, turn: 2, usage(3, 1, 0, 0)),
        ])
        // 没写 seedLength：抄来的行时间早于本会话创建
        try write("unseeded", file: "session.v1.jsonl", [
            header("unseeded", version: 1, extra: #","parentSession":"p""#),
            row("assistant/message", seq: 1, at: -5000, #"{"turn":1,"step":0,"usage":\#(usage(100, 10, 0, 0))}"#),
            message(3, turn: 2, usage(5, 2, 0, 0)),
        ])
        let d = try await refresh()
        XCTAssertEqual(sum(d.filter { $0.sessionId == "seeded" }).total, 4)
        XCTAssertEqual(sum(d.filter { $0.sessionId == "unseeded" }).total, 7)
    }

    func testOldChunkRowsAndMessageAreOneCall() async throws {
        try write("a", file: "session.jsonl", [
            header("a", version: 0), route(0), start(1),
            row("assistant/chunk", seq: 2, #"{"turn":1,"step":0,"chunk":{"type":"usage","usage":\#(usage(9, 9, 0, 0))}}"#),
            message(3, usage(10, 10, 0, 0)),
            start(4, step: 1),                                  // 被打断：只有流里的用量
            row("assistant/chunk", seq: 5, #"{"turn":1,"step":1,"chunk":{"type":"usage","usage":\#(usage(1, 1, 0, 0))}}"#),
        ])
        let d = try await refresh()
        XCTAssertEqual(sum(d).total, 22)
    }

    func testCompactionIsItsOwnCallAndServedModelWins() async throws {
        let served = #"{"kind":"model","model":"alias","replayState":{"response":{"responseModel":"deepseek-v4-flash"}}}"#
        try write("a", [
            header("a", version: 4), route(0), start(1),
            row("compaction/summary", seq: 5, #"{"compactionId":"c","provider":"p","model":"sum-model","usage":\#(usage(300, 30, 0, 0))}"#),
            message(7, usage(10, 1, 0, 0), source: served),
        ])
        let d = try await refresh()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: d.map { ($0.model, $0.tokens.total) }),
                       ["sum-model": 330, "deepseek-v4-flash": 11])
        XCTAssertEqual(d.first { $0.model == "deepseek-v4-flash" }?.timing?.millis, 2000, "压缩占的时间不算进回复")
    }

    /// 崩溃留下的半帧：前面的照算，不判失败；写完后重读补上
    func testTornLastFrameKeepsEarlierRows() async throws {
        let cache = FileMtimeCache()
        let lines = [header("a", version: 4), message(1, usage(10, 1, 0, 0))]
        let next = message(2, turn: 2, usage(20, 2, 0, 0))
        try write("a", lines, tornTail: next)
        let torn = try await refresh(cache)
        XCTAssertEqual(sum(torn).total, 11)
        try write("a", lines + [next])
        let whole = try await refresh(cache)
        XCTAssertEqual(sum(whole).total, 33)
    }

    /// 数据坏了：跳过这个会话、保留上次的数，别的会话照读
    func testCorruptFileKeepsPreviousNumbers() async throws {
        let cache = FileMtimeCache()
        let url = try write("a", [header("a", version: 4), message(1, usage(10, 1, 0, 0))])
        _ = try await refresh(cache)
        try Data([0x28, 0xB5, 0x2F, 0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3, 4, 5, 6, 7, 8, 9]).write(to: url)
        try write("b", [header("b", version: 4), message(1, usage(5, 0, 0, 0))])
        let context = ScanContext(providerID: "dsh")
        let d = try await ScanContext.$current.withValue(context) { try await refresh(cache) }
        XCTAssertEqual(sum(d).total, 16)
    }

    func testSubagentUsageBelongsToTheOutermostSession() async throws {
        try write("main", [header("main", version: 4), row("session/title", seq: 0, #"{"title":"主会话"}"#),
                           message(1, usage(10, 0, 0, 0))])
        try write("sub", [header("sub", version: 4, extra: #","parentSession":"main","origin":"subagent""#),
                          message(5, usage(20, 0, 0, 0))])
        try write("subsub", [header("subsub", version: 4, extra: #","parentSession":"sub","origin":"subagent""#),
                             message(6, usage(30, 0, 0, 0))])
        try write("orphan", [header("orphan", version: 4, extra: #","parentSession":"gone","origin":"subagent""#),
                             message(7, usage(40, 0, 0, 0))])
        let d = try await refresh()
        let detail = LedgerDetailAggregator.aggregate(providerId: "dsh", details: d, window: .all,
                                                      now: Date(timeIntervalSince1970: Double(t0) / 1000))
        XCTAssertEqual(Set(detail.sessions.map { "\($0.title) \($0.tokens.total)" }), ["主会话 60", "demo 40"])
    }

    func testMissingDirectoryIsNotAnError() async throws {
        let d = try await refresh()
        XCTAssertTrue(d.isEmpty)
    }
}
