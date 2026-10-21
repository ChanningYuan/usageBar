import XCTest
@testable import usageBarCore

final class QuotaReadStateTests: XCTestCase {
    func testDisableAndReenableNeverRevivesOldResult() {
        var revisions = QuotaReadGenerations()
        let old = revisions.capture("codex")
        XCTAssertTrue(revisions.mayCommit("codex", token: old, enabled: true, cancelled: false))
        revisions.invalidate("codex")
        XCTAssertFalse(revisions.mayCommit("codex", token: old, enabled: false, cancelled: false))
        XCTAssertFalse(revisions.mayCommit("codex", token: old, enabled: true, cancelled: false))
        let current = revisions.capture("codex")
        XCTAssertNotEqual(old, current)
        XCTAssertTrue(revisions.mayCommit("codex", token: current, enabled: true, cancelled: false))
    }

    func testRevocationDoesNotInvalidateUnrelatedProvider() {
        var revisions = QuotaReadGenerations()
        let claude = revisions.capture("claude-code")
        _ = revisions.capture("qoder")
        revisions.invalidate("qoder")
        XCTAssertTrue(revisions.mayCommit("claude-code", token: claude, enabled: true, cancelled: false))
        XCTAssertFalse(revisions.mayCommit("claude-code", token: claude, enabled: true, cancelled: true))
    }

    func testValidZeroWindowIsEvidenceButEmptyOrFailedResponseIsNot() {
        let zero = RateLimitWindow(kind: "session", label: "5h", usedPercent: 0)
        XCTAssertTrue(QuotaReadEvidence.isTrusted(snapshot(windows: [zero])))
        XCTAssertFalse(QuotaReadEvidence.isTrusted(snapshot()))
        XCTAssertFalse(QuotaReadEvidence.isTrusted(snapshot(windows: [zero], error: .network)))
        XCTAssertFalse(QuotaReadEvidence.isTrusted(snapshot(windows: [zero], error: .notLoggedIn)))
        XCTAssertFalse(QuotaReadEvidence.isTrusted(snapshot(windows: [
            RateLimitWindow(kind: "session", label: "5h", usedPercent: .nan)])))
    }

    func testExplicitZeroCreditAndSpendCapAreEvidence() {
        XCTAssertTrue(QuotaReadEvidence.isTrusted(snapshot(credits: .init(hasCredits: false, unlimited: false, balance: "0"))))
        XCTAssertFalse(QuotaReadEvidence.isTrusted(snapshot(credits: .init(hasCredits: false, unlimited: false, balance: nil))))
        XCTAssertFalse(QuotaReadEvidence.isTrusted(snapshot(credits: .init(hasCredits: true, unlimited: false, balance: "unknown"))))
        XCTAssertTrue(QuotaReadEvidence.isTrusted(RateLimitSnapshot(providerId: "codex", windows: [], capturedAt: Date(),
            spendCap: .init(limit: "0", used: "0", remainingPercent: nil, resetsAt: nil))))
    }

    func testSummaryKeepsARealZeroWindowWithItsLabelAndUnit() {
        let percent = snapshot(windows: [.init(kind: "weekly", label: "7 天", usedPercent: 0)])
        XCTAssertEqual(QuotaReadEvidence.summaryLines(percent), ["7 天：已用 0%"])
        let credits = RateLimitSnapshot(providerId: "doubao-work",
            windows: [.init(kind: "session", label: "5 小时", usedPercent: 0, used: 0, total: 100,
                            valueText: "已用 0/100")], capturedAt: Date())
        XCTAssertEqual(QuotaReadEvidence.summaryLines(credits), ["5 小时：已用 0/100 积分"])
    }

    func testSummaryDoesNotDropCreditOnlyOrSpendCapZero() {
        XCTAssertEqual(QuotaReadEvidence.summaryLines(snapshot(
            credits: .init(hasCredits: false, unlimited: false, balance: "0"))), ["按量余额：0 美元"])
        let cap = RateLimitSnapshot(providerId: "codex", windows: [], capturedAt: Date(),
            spendCap: .init(limit: "0", used: "0", remainingPercent: nil, resetsAt: nil))
        XCTAssertEqual(QuotaReadEvidence.summaryLines(cap), ["支出上限：已用 0/0 美元"])
    }

    func testSummaryNeverInventsZeroForFailedMissingOrInvalidData() {
        XCTAssertTrue(QuotaReadEvidence.summaryLines(snapshot()).isEmpty)
        XCTAssertTrue(QuotaReadEvidence.summaryLines(snapshot(
            windows: [.init(kind: "weekly", label: "7 天", usedPercent: 0)], error: .network)).isEmpty)
        XCTAssertTrue(QuotaReadEvidence.summaryLines(snapshot(
            windows: [.init(kind: "weekly", label: "7 天", usedPercent: .nan)])).isEmpty)
    }

    private func snapshot(windows: [RateLimitWindow] = [], error: RateLimitError? = nil,
                          credits: RateLimitCredits? = nil) -> RateLimitSnapshot {
        RateLimitSnapshot(providerId: "codex", windows: windows, planType: "synthetic", capturedAt: Date(),
            error: error, credits: credits, headline: "synthetic text alone is not quota evidence")
    }
}
