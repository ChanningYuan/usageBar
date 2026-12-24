import XCTest
import usageBarCore
@testable import usageBarProviders

/// Exercise the file reader, cache and both aggregators together, as in a real refresh.
final class PiTests: XCTestCase {
    private var home: URL!
    private var directory: URL { home.appendingPathComponent(".pi/agent/sessions", isDirectory: true) }
    private let cache = FileMtimeCache()
    private var provider: PiProvider { PiProvider(directory: directory, cache: cache) }
    private let header = #"{"type":"session","version":3,"id":"parent","cwd":"/work/demo","timestamp":"2026-12-23T01:00:00.000Z"}"#
    private let answer = #"{"type":"message","id":"a1","timestamp":"2026-12-23T01:00:03.000Z","message":{"role":"assistant","model":"demo","responseModel":"demo-actual","durationMs":2000,"usage":{"input":10,"output":40,"reasoning":20,"cacheRead":80,"cacheWrite":10,"cacheWrite1h":3,"totalTokens":140,"cost":{"input":0.01,"output":0.04,"cacheRead":0.02,"cacheWrite":0.03,"total":0.1}}}}"#
    private let child = #"{"type":"session","id":"child","timestamp":"2026-12-23T01:01:00Z","parentSession":"/work/parent.jsonl"}"#
    private let next = #"{"type":"message","id":"a2","timestamp":"2026-12-23T01:01:04Z","message":{"role":"assistant","model":"another","usage":{"input":20,"output":5,"cacheRead":5,"cacheWrite":0,"cost":{"total":0.03}}}}"#

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("pi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    @discardableResult
    private func write(_ lines: [String], file: String = "parent", tail: String = "") throws -> URL {
        let dir = directory.appendingPathComponent("--work-demo--")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(file + ".jsonl")
        try Data((lines.joined(separator: "\n") + "\n" + tail).utf8).write(to: url)
        return url
    }

    @discardableResult
    private func refresh(_ expected: Int, window: TimeWindow = .all, now: Date = Date()) async throws -> ProviderDetail {
        _ = try await provider.fetchDailyRecords()
        let entries = await cache.allEntries()
        XCTAssertTrue(entries.allSatisfy { $0.recordsMatchDetails(provider: "pi") })
        let ds = entries.flatMap(\.details)
        let stats = DailyAggregator.aggregate(allDailyRecords: entries.flatMap(\.records),
                                               details: ds, providerIds: ["pi"], now: now)
        let list = try XCTUnwrap(stats.first { $0.time == window.id })
        let d = LedgerDetailAggregator.aggregate(providerId: "pi", details: ds, window: window, now: now)
        XCTAssertEqual([list.token, d.tokens.total, d.models.map { $0.tokens.total }.reduce(0,+),
                        d.sessions.map { $0.tokens.total }.reduce(0,+)], Array(repeating: expected, count: 4))
        XCTAssertEqual(d.hitRate, list.hitRate, accuracy: 1e-10)
        XCTAssertEqual(d.models.map(\.cost).reduce(0,+), d.cost, accuracy: 1e-10)
        XCTAssertEqual(d.sessions.map(\.cost).reduce(0,+), d.cost, accuracy: 1e-10)
        return d
    }

    func testDirectoryResolutionAndIsolation() throws {
        func path(_ env: [String: String], isolated: Bool = false) -> String {
            PiProvider.resolveDirectory(home: home, environment: env, isolated: isolated).standardizedFileURL.path
        }
        XCTAssertEqual(path([:]), directory.standardizedFileURL.path)
        let custom = home.appendingPathComponent("custom")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let agent = ["PI_CODING_AGENT_DIR": "~/custom"]
        XCTAssertEqual(path(agent), custom.appendingPathComponent("sessions").standardizedFileURL.path)
        try Data(#"{"sessionDir":"~/stored"}"#.utf8).write(to: custom.appendingPathComponent("settings.json"))
        XCTAssertEqual(path(agent), home.appendingPathComponent("stored").standardizedFileURL.path)
        var env = agent
        env["PI_CODING_AGENT_SESSION_DIR"] = "~/override"
        XCTAssertEqual(path(env), home.appendingPathComponent("override").standardizedFileURL.path)
        XCTAssertEqual(path(env, isolated: true), directory.standardizedFileURL.path)
    }

    func testMissingDirectoryNoUsageAndNonSessionFile() async throws {
        try await refresh(0)
        try write([header, #"{"type":"model_change","modelId":"demo"}"#])
        try write([answer], file: "other")
        try await refresh(0)
    }

    func testFourColumnsSubsetsActualModelAndReportedDollars() async throws {
        try write([header, answer])
        let d = try await refresh(140)
        XCTAssertEqual(d.tokens, TokenBreakdown(input: 10, output: 40, cacheCreate5m: 7, cacheCreate1h: 3,
                                               cacheRead: 80, reasoning: 20))
        XCTAssertEqual(d.hitRate, 0.8, accuracy: 1e-10)
        XCTAssertEqual(d.models.first?.tokensPerSecond, 20)
        XCTAssertEqual(d.models.first?.modelId, "demo-actual")
        XCTAssertEqual(d.sessions.first?.title, "demo")
        XCTAssertEqual(d.cost, 0.1)
        XCTAssertEqual(d.dollarBreakdown, DollarBreakdown(input: 0.01, output: 0.04, cacheRead: 0.02, cacheWrite: 0.03))
    }

    func testToolAndSummaryCostsCountOnceAndDoNotChangeGenerationSpeed() async throws {
        try write([header, answer,
            #"{"type":"message","timestamp":"2026-12-23T01:00:05Z","message":{"role":"toolResult","durationMs":1200,"usage":{"input":2,"output":1,"cost":{"total":0.01}}}}"#,
            #"{"type":"compaction","timestamp":"2026-12-23T01:00:07Z","tokensBefore":12000,"usage":{"input":20,"output":4,"cost":{"total":0.02}}}"#,
            #"{"type":"branch_summary","timestamp":"2026-12-23T01:00:09Z","usage":{"input":5,"output":1,"cost":{"total":0.03}}}"#,
            #"{"type":"usage","kind":"cache_warm","timestamp":"2026-12-23T01:01:00Z","model":"demo-actual","usage":{"input":1,"cacheWrite":2,"cost":{"total":0.04}}}"#,
            #"{"type":"custom","usage":{"input":9999}}"#,
            #"{"type":"message","message":{"role":"user","usage":{"input":9999}}}"#])
        let d = try await refresh(140 + 3 + 24 + 6 + 3)
        XCTAssertEqual(d.cost, 0.2, accuracy: 1e-10)
        XCTAssertNil(d.dollarBreakdown, "some calls only have a total")
        XCTAssertEqual(d.models.first?.tokensPerSecond, 20)
        XCTAssertEqual(d.models.last?.tokens.total, 33)
        XCTAssertNil(d.models.last?.tokensPerSecond)
    }

    func testCloneDropsCopiedMessagesAndSummariesEvenAfterParentIsRemoved() async throws {
        let summary = #"{"type":"compaction","id":"s","timestamp":"2026-12-23T01:00:10Z","usage":{"input":8}}"#
        let parent = try write([header, answer, summary])
        try write([child, answer, summary, next], file: "branch")
        let d = try await refresh(178)
        XCTAssertEqual(d.sessions.first { $0.sessionId == "child" }?.tokens.total, 30)
        try FileManager.default.removeItem(at: parent)
        try write([child, answer, summary, next, #"{"type":"session_info","name":"分支"}"#], file:"branch")
        let after = try await refresh(178)
        XCTAssertEqual(after.sessions.first { $0.sessionId == "child" }?.title, "分支")
    }

    func testFreshScanWithoutParentAndNoTraversalOfItsPath() async throws {
        try write([child, answer, next], file: "branch")
        let d = try await refresh(30)
        XCTAssertEqual(d.cost, 0.03)
    }

    func testAllRealBranchesCountButRepeatedEntryDoesNot() async throws {
        try write([header, answer, answer, next])
        let d = try await refresh(170)
        XCTAssertEqual(d.models.count, 2)
        XCTAssertEqual(d.sessions.count, 1)
    }

    func testRenameClearAndFirstUserText() async throws {
        let user = #"{"type":"message","message":{"role":"user","content":[{"type":"image"},{"type":"text","text":" 核对清单 "}]}}"#
        let renamed = #"{"type":"session_info","name":"验收"}"#
        try write([header,user,answer,renamed])
        let named = try await refresh(140)
        XCTAssertEqual(named.sessions.first?.title, "验收")
        try write([header,user,answer,renamed,#"{"type":"session_info","name":""}"#])
        let cleared = try await refresh(140)
        XCTAssertEqual(cleared.sessions.first?.title, "核对清单")
    }

    func testLegacyNestedTimestampAndUnknownPrice() async throws {
        try write([#"{"type":"session","id":"old"}"#,
                   #"{"type":"message","message":{"role":"user","content":"旧对话"}}"#,
                   #"{"type":"message","message":{"role":"assistant","timestamp":1798000000000,"model":"unknown-pi-test","usage":{"input":7,"output":2,"cost":{"total":0}}}}"#])
        let d = try await refresh(9)
        XCTAssertEqual(d.unpricedTokens, 9)
        XCTAssertEqual(d.sessions.first?.title, "旧对话")
        XCTAssertNil(d.models.first?.timing)
    }

    func testActualZeroAndPartialPricingForSameModel() async throws {
        let zero = #"{"type":"usage","model":"unknown-pi-test","timestamp":"2026-12-23T01:00:02Z","usage":{"input":5,"cost":{"total":0,"totalFromProvider":true}}}"#
        let noPrice = #"{"type":"usage","model":"unknown-pi-test","timestamp":"2026-12-23T01:00:03Z","usage":{"input":7}}"#
        try write([header, zero, noPrice])
        let d = try await refresh(12)
        XCTAssertEqual(d.unpricedTokens, 7)
        XCTAssertEqual(d.models.first?.unpricedTokens, 7)
        XCTAssertEqual(d.sessions.first?.unpricedTokens, 7)
    }

    func testBilledTotalTakesPrecedenceOverCatalogAndDoesNotInventASplit() async throws {
        try write([header,answer.replacingOccurrences(of: #""total":0.1"#, with: #""total":0.06,"totalFromProvider":true"#)])
        let d = try await refresh(140)
        XCTAssertEqual(d.cost, 0.06)
        XCTAssertNil(d.dollarBreakdown)
    }

    func testDailyBucketsAndTimingWithLegacyCalls() async throws {
        try write([header,answer,next.replacingOccurrences(of:"12-23",with:"12-24")])
        let now = try XCTUnwrap(ISODateParser.parse("2026-12-24T01:01:04Z"))
        try await refresh(30, window: .today, now: now)
        try await refresh(140, window: .yesterday, now: now)
        let d = try await refresh(170)
        XCTAssertEqual(d.models.first?.timing, GenerationTiming(output: 40, millis: 2000))
        XCTAssertNil(d.models.last?.timing)
    }

    func testCacheHitThenAppendThenDeleteKeepsBothTotals() async throws {
        try write([header,answer])
        try await refresh(140)
        let scan = ScanContext(providerID: "pi")
        let p = provider
        let records = try await ScanContext.$current.withValue(scan) { try await p.fetchDailyRecords() }
        XCTAssertEqual(records.first?.token, 140)
        XCTAssertEqual(scan.snapshot().cacheHits, 1)
        XCTAssertEqual(scan.snapshot().bytesRead, 0)
        let file = try write([header,answer,next])
        try await refresh(170)
        try FileManager.default.removeItem(at: file)
        try await refresh(170)
        let count = await cache.count()
        XCTAssertEqual(count, 1)
    }

    func testBrokenLinePartialTailAndTruncatedFile() async throws {
        try write([header,answer,"{bad",next], tail: #"{"type":"message""#)
        let scan = ScanContext(providerID: "pi")
        let p = provider
        _ = try await ScanContext.$current.withValue(scan) { try await p.fetchDailyRecords() }
        XCTAssertEqual(scan.snapshot().malformedLines, 1)
        try await refresh(170)
        try write(["{bad"])
        try write([#"{"type":"session","id":"good"}"#,next],file:"other")
        try await refresh(200)
    }

    func testHeaderOnlyRewriteDoesNotEraseHistory() async throws {
        try write([header, answer])
        try await refresh(140)
        try write([header], tail: #"{"type":"message""#)
        try await refresh(140)
        try write([header, answer, next])
        try await refresh(170)
    }

    func testSameMillisecondCloneUsesOriginalRequestStart() async throws {
        let clone = child.replacingOccurrences(of: "01:01:00Z", with: "01:00:03.000Z")
        let copied = answer.replacingOccurrences(of: #""role":"assistant""#,
                                                  with: #""role":"assistant","timestamp":1797987601000"#)
        try write([header, copied])
        try write([clone, copied, next], file: "copy")
        try await refresh(170)
    }

    func testDiskRoundTripPreservesNativePricesAndTiming() async throws {
        try write([header,answer])
        let target = home.appendingPathComponent("ledger.json")
        let disk = FileMtimeCache(persistenceURL: target)
        _ = try await PiProvider(directory: directory, cache: disk).fetchDailyRecords()
        let saved = await disk.saveToDisk()
        XCTAssertEqual(saved, .saved(1))
        try FileManager.default.removeItem(at: directory)
        let reopened = FileMtimeCache(persistenceURL: target)
        let loaded = await reopened.loadFromDisk()
        XCTAssertEqual(loaded, .loaded(1))
        let d = LedgerDetailAggregator.aggregate(providerId: "pi", details: await reopened.details(forProvider: "pi"), window: .all)
        XCTAssertEqual(d.tokens.total, 140)
        XCTAssertEqual(d.cost, 0.1)
        XCTAssertEqual(d.dollarBreakdown?.cacheRead, 0.02)
        XCTAssertEqual(d.models.first?.tokensPerSecond, 20)
    }
}
