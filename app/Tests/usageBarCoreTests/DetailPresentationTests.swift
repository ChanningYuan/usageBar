import XCTest
import usageBarCore
@testable import usageBarProviders

/// v0.3.51：命中率口径、会话短 ID、没有价目的用量。
final class DetailPresentationTests: XCTestCase {
    private let noPrice = "no-such-model-\(UUID().uuidString)"

    private func detail(_ session: String, _ model: String, date: String = "2026-12-20",
                        _ tokens: TokenBreakdown, nativeCost: Double? = nil) -> FileDetailRecord {
        FileDetailRecord(provider: "dsh", date: date, sessionId: session, title: "t", model: model,
                         lastActivity: Date(timeIntervalSince1970: 1_780_000_000), tokens: tokens, nativeCost: nativeCost)
    }

    // MARK: 命中率 = 缓存读 / 全部输入

    func testHitRateExcludesOutputAndCountsCacheWrites() {
        XCTAssertEqual(TokenBreakdown(input: 20, output: 20, cacheRead: 80).hitRate, 0.8, accuracy: 1e-9)
        XCTAssertEqual(TokenBreakdown(input: 10, output: 500, cacheCreate5m: 5, cacheCreate1h: 5, cacheRead: 80).hitRate,
                       0.8, accuracy: 1e-9)
        XCTAssertEqual(TokenBreakdown(output: 5).hitRate, 0)
    }

    func testListAndDetailShowTheSameHitRate() {
        let ds = [detail("a", "m", TokenBreakdown(input: 20, output: 20, cacheRead: 80)),
                  detail("b", "m", date: "2026-12-19", TokenBreakdown(input: 100, output: 900, cacheCreate5m: 50, cacheRead: 50))]
        let stats = DailyAggregator.aggregate(allDailyRecords: CodexProvider.dailyRecords(from: ds, provider: "dsh"),
                                              details: ds, providerIds: ["dsh"])
        let hero = LedgerDetailAggregator.aggregate(providerId: "dsh", details: ds, window: .all)
        let all = stats.first { $0.time == "all" }!
        XCTAssertEqual(all.hitRate, hero.hitRate, accuracy: 1e-9)
        XCTAssertEqual(all.hitRate, 130.0 / 300, accuracy: 1e-9)
        XCTAssertEqual(all.token, 1220, "总数不变")
    }

    /// 只有日记录、没有明细的老历史：退回旧算法，不会超过 100%
    func testHitRateWithoutOrWithExcessDetails() {
        let day = FileDailyRecord(provider: "dsh", date: "2026-12-20", token: 100, cachedToken: 60)
        func rate(_ ds: [FileDetailRecord]) -> Double {
            DailyAggregator.aggregate(allDailyRecords: [day], details: ds, providerIds: ["dsh"]).first { $0.time == "all" }!.hitRate
        }
        XCTAssertEqual(rate([]), 0.6, accuracy: 1e-9)
        XCTAssertEqual(rate([detail("a", "m", TokenBreakdown(output: 999))]), 1, accuracy: 1e-9)
    }

    // MARK: 短 ID

    func testShortIDsUseTheEndAndGrowOnlyWhenTheyCollide() {
        let ids = ["session-aaaa-11112222", "session-aaaa-33334444", "x-0001-99998888", "y-0002-99998888", "s1", "11112222"]
        let short = SessionShortID.make(all: ids)
        XCTAssertEqual(short["session-aaaa-33334444"], "33334444")
        XCTAssertEqual(short["s1"], "s1")
        XCTAssertEqual(short["11112222"], "11112222")
        XCTAssertEqual(short["session-aaaa-11112222"], "aaa-11112222")
        XCTAssertEqual(Set(short.values).count, ids.count)
        for (id, s) in short { XCTAssertTrue(id.hasSuffix(s)) }
    }

    func testDetailSessionsAreDistinguishable() {
        let ds = (0..<5).map { detail("session-0000000\($0)", "m", TokenBreakdown(input: 1)) }
        let d = LedgerDetailAggregator.aggregate(providerId: "dsh", details: ds, window: .all)
        XCTAssertEqual(Set(d.sessions.map(\.subtitle)).count, 5)
    }

    // MARK: 没有价目

    func testUnpricedTokensAreReportedForTotalAndSession() {
        let ds = [detail("only", noPrice, TokenBreakdown(input: 100, output: 10)),
                  detail("mixed", noPrice, TokenBreakdown(input: 7)),
                  detail("mixed", "billed", TokenBreakdown(input: 50), nativeCost: 2)]
        let d = LedgerDetailAggregator.aggregate(providerId: "dsh", details: ds, window: .all)
        XCTAssertEqual(d.unpricedTokens, 117)
        XCTAssertEqual(d.cost, 2, accuracy: 1e-9)
        let by = Dictionary(uniqueKeysWithValues: d.sessions.map { ($0.sessionId, $0) })
        XCTAssertEqual(by["only"]?.unpricedTokens, by["only"]?.tokens.total)
        XCTAssertEqual(by["mixed"]?.unpricedTokens, 7)
    }
}
