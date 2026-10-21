import XCTest
@testable import usageBarCore

final class ReadLifecycleLogTests: XCTestCase {
    func testTracksDistinctRoundsAndTheirOriginalTriggers() {
        var log = ReadLifecycleLog(providerIDs: ["codex", "cursor"], now: 100)
        let startup = log.begin(trigger: .startup, now: 100)
        let retry = log.begin(trigger: .retry, now: 102)
        log.record(.providerFinished, round: startup, provider: "codex", outcome: .ready, now: 105)
        log.record(.providerFinished, round: retry, provider: "cursor", outcome: .failed,
                   failure: .networkUnavailable, now: 106)
        XCTAssertEqual(log.events.map(\.trigger), [.startup, .retry, .startup, .retry])
        XCTAssertEqual(log.events.map(\.elapsed), [0, 2, 5, 6])
        XCTAssertEqual(log.events.last?.failure, .networkUnavailable)
    }

    func testDoesNotAcceptPrivateProviderTextOrUnknownRound() {
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 100)
        log.record(.diagnosticCopied, now: 100)
        XCTAssertTrue(log.events.isEmpty)
        let round = log.begin(trigger: .manual, now: 100)
        log.record(.detected, round: round, provider: "/Users/private/account@example.invalid", now: 101)
        log.record(.finished, round: 999, now: 102)
        XCTAssertEqual(log.events.count, 1)
        XCTAssertFalse(log.render().contains("private"))
        XCTAssertFalse(log.render().contains("@"))
    }

    func testBoundedInMemoryRetentionAndReportSize() {
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 0)
        for n in 0..<256 {
            let round = log.begin(trigger: .automatic, now: Double(n))
            log.record(.providerFinished, round: round, provider: "codex", outcome: .failed,
                       failure: .cacheIncompatible, now: Double(n) + 0.5)
            log.record(.finished, round: round, now: Double(n) + 0.6)
        }
        XCTAssertEqual(log.events.count, ReadLifecycleLog.maximumEvents)
        XCTAssertEqual(log.events.first?.round, 214)
        XCTAssertEqual(log.events.last?.round, 256)
        XCTAssertLessThan(log.render().utf8.count, 32 * 1024)
    }

    func testSlowRoundKeepsItsTriggerAfterOldEventsAreEvicted() {
        var log = ReadLifecycleLog(providerIDs: ["codex", "cursor"], now: 0)
        let slow = log.begin(trigger: .startup, now: 0)
        for n in 1...128 {
            let retry = log.begin(trigger: .retry, now: Double(n))
            log.record(.finished, round: retry, now: Double(n) + 0.5)
        }
        log.record(.providerFinished, round: slow, provider: "codex", outcome: .ready, now: 200)
        XCTAssertEqual(log.events.last?.trigger, .startup)
        XCTAssertEqual(log.events.last?.round, slow)
    }

    func testEventVocabularyIncludesUserAndFirstResultActions() {
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 100)
        let round = log.begin(trigger: .startup, now: 100)
        for kind in ReadLifecycleKind.allCases where kind != .started {
            log.record(kind, round: round, provider: "codex", now: 101)
        }
        XCTAssertEqual(Set(log.events.map(\.kind)), Set(ReadLifecycleKind.allCases))
        XCTAssertTrue(log.render().contains("firstResultDisplayed"))
        XCTAssertTrue(log.render().contains("diagnosticCopied"))
    }

    func testUnfinishedRoundsAreAlsoBoundedAndLossIsVisible() {
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 0)
        for n in 0..<1024 { log.begin(trigger: .manual, now: Double(n)) }
        XCTAssertEqual(log.events.count, ReadLifecycleLog.maximumEvents)
        XCTAssertEqual(log.retainedTriggerCount, ReadLifecycleLog.maximumEvents)
        XCTAssertEqual(log.discardedUnfinishedRounds, 896)
        XCTAssertTrue(log.render().contains("896"))
    }

    func testAccountResultDoesNotInventNetworkStartEvent() {
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 0)
        log.recordStandalone(.firstResultDisplayed, trigger: .account, provider: "codex", now: 3)
        XCTAssertEqual(log.events.count, 1)
        XCTAssertEqual(log.events.first?.kind, .firstResultDisplayed)
        XCTAssertEqual(log.events.first?.trigger, .account)
        XCTAssertEqual(log.events.first?.elapsed, 3)
    }

    func testRejectedStandaloneEventsCannotAccumulateHiddenRounds() {
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 0)
        for _ in 0..<1024 {
            log.recordStandalone(.firstResultDisplayed, trigger: .account, provider: "private-value")
        }
        XCTAssertEqual(log.latestRound, 0)
        XCTAssertEqual(log.retainedTriggerCount, 0)
        XCTAssertTrue(log.events.isEmpty)
    }

    func testOwnedQuotaFirstResultKeepsExplicitRoundAndOriginalTrigger() {
        for trigger in [ReadTrigger.startup, .manual, .retry] {
            var log = ReadLifecycleLog(providerIDs: ["doubao-work", "codex"], now: 0)
            let owned = log.begin(trigger: trigger, now: 0)
            _ = log.begin(trigger: .automatic, now: 1)
            log.recordFirstResult(round: owned, provider: "doubao-work", now: 2)
            XCTAssertEqual(log.latestRound, 2, "An owned result must not invent an account round")
            XCTAssertEqual(log.events.last?.round, owned)
            XCTAssertEqual(log.events.last?.trigger, trigger)
            XCTAssertEqual(log.events.last?.kind, .firstResultDisplayed)
        }
    }

    func testIndependentQuotaResultDoesNotBorrowSameProviderActiveRound() {
        var log = ReadLifecycleLog(providerIDs: ["doubao-work"], now: 0)
        let active = log.begin(trigger: .startup, now: 0)
        log.recordFirstResult(round: nil, provider: "doubao-work", now: 1)
        XCTAssertNotEqual(log.events.last?.round, active)
        XCTAssertEqual(log.events.last?.trigger, .account)
    }
}
