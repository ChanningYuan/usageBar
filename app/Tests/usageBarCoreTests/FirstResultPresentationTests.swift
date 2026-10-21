import XCTest
@testable import usageBarCore

final class FirstResultPresentationTests: XCTestCase {
    func testBackgroundReadinessDoesNotConfirmPresentation() throws {
        var gate = FirstResultPresentation(providerIDs: ["codex"])
        gate.offer(provider: "codex", kind: .usage, round: 1, trigger: .startup)
        let evidence = try XCTUnwrap(gate.evidence(provider: "codex", kind: .usage))
        XCTAssertFalse(gate.hasPresented)
        XCTAssertNil(gate.confirm(evidence, visibility: visibility(wasDrawn: false)))
        XCTAssertNil(gate.confirm(evidence, visibility: visibility(windowVisible: false)))
        XCTAssertFalse(gate.hasPresented)
        XCTAssertEqual(gate.pendingCount, 1)
    }

    func testHiddenMinimizedOccludedOrClippedValueCannotCountAsShown() throws {
        var gate = FirstResultPresentation(providerIDs: ["codex"])
        gate.offer(provider: "codex", kind: .usage, round: 1, trigger: .startup)
        let evidence = try XCTUnwrap(gate.evidence(provider: "codex", kind: .usage))
        for state in [visibility(windowUnoccluded: false), visibility(windowMiniaturized: true),
                      visibility(viewHidden: true), visibility(valueFullyVisible: false)] {
            XCTAssertNil(gate.confirm(evidence, visibility: state))
        }
        XCTAssertFalse(gate.hasPresented)
    }

    func testVisibleActualResultConfirmsOnlyOnceAndKeepsItsOrigin() throws {
        var gate = FirstResultPresentation(providerIDs: ["doubao-work", "codex"])
        gate.offer(provider: "doubao-work", kind: .quota, round: 3, trigger: .retry)
        gate.offer(provider: "codex", kind: .usage, round: 4, trigger: .manual)
        let quota = try XCTUnwrap(gate.evidence(provider: "doubao-work", kind: .quota))
        let accepted = try XCTUnwrap(gate.confirm(quota, visibility: visibility()))
        XCTAssertEqual(accepted.round, 3)
        XCTAssertEqual(accepted.trigger, .retry)
        XCTAssertTrue(gate.hasPresented)
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertNil(gate.confirm(quota, visibility: visibility()))
        gate.offer(provider: "codex", kind: .usage, round: 5, trigger: .automatic)
        XCTAssertEqual(gate.pendingCount, 0)
    }

    func testReplacementRejectsAnOldAsynchronousDrawingCallback() throws {
        var gate = FirstResultPresentation(providerIDs: ["codex"])
        gate.offer(provider: "codex", kind: .quota, round: 1, trigger: .startup)
        let old = try XCTUnwrap(gate.evidence(provider: "codex", kind: .quota))
        gate.offer(provider: "codex", kind: .quota, round: 2, trigger: .retry)
        XCTAssertNil(gate.confirm(old, visibility: visibility()))
        let current = try XCTUnwrap(gate.evidence(provider: "codex", kind: .quota))
        XCTAssertNotNil(gate.confirm(current, visibility: visibility()))
    }

    func testRevokingQuotaDoesNotInvalidateVisibleLocalHistory() throws {
        var gate = FirstResultPresentation(providerIDs: ["codex"])
        gate.offer(provider: "codex", kind: .quota, round: nil, trigger: .account)
        gate.offer(provider: "codex", kind: .usage, round: 1, trigger: .startup)
        let quota = try XCTUnwrap(gate.evidence(provider: "codex", kind: .quota))
        gate.invalidate(provider: "codex", kind: .quota)
        XCTAssertNil(gate.confirm(quota, visibility: visibility()))
        let history = try XCTUnwrap(gate.evidence(provider: "codex", kind: .usage))
        XCTAssertNotNil(gate.confirm(history, visibility: visibility()))
    }

    func testPendingEvidenceIsBoundedAndAcceptsOnlyRegisteredToolCategories() {
        var gate = FirstResultPresentation(providerIDs: ["codex", "doubao-work"])
        for round in 1...1000 {
            for provider in ["codex", "doubao-work", "private-account@example.invalid"] {
                for kind in [FirstResultKind.usage, .quota] {
                    gate.offer(provider: provider, kind: kind, round: round, trigger: .automatic)
                }
            }
        }
        XCTAssertEqual(gate.pendingCount, 4)
        XCTAssertNil(gate.evidence(provider: "private-account@example.invalid", kind: .quota))
    }

    func testDelayedPresentationKeepsOriginAfterEventRingEvictsItsRead() throws {
        var gate = FirstResultPresentation(providerIDs: ["codex"])
        var log = ReadLifecycleLog(providerIDs: ["codex"], now: 0)
        let original = log.begin(trigger: .startup, now: 0)
        gate.offer(provider: "codex", kind: .usage, round: original, trigger: .startup)
        log.record(.finished, round: original, now: 1)
        for n in 1...128 {
            let next = log.begin(trigger: .automatic, now: Double(n + 1))
            log.record(.finished, round: next, now: Double(n + 1))
        }
        XCTAssertNil(log.trigger(for: original))
        let evidence = try XCTUnwrap(gate.evidence(provider: "codex", kind: .usage))
        let accepted = try XCTUnwrap(gate.confirm(evidence, visibility: visibility()))
        log.recordFirstResult(round: accepted.round, provider: accepted.provider,
                              originalTrigger: accepted.trigger, now: 200)
        XCTAssertEqual(log.events.last?.round, original)
        XCTAssertEqual(log.events.last?.trigger, .startup)
        XCTAssertEqual(log.events.last?.kind, .firstResultDisplayed)
        XCTAssertEqual(log.events.last?.elapsed, 200)
        XCTAssertEqual(log.events.filter { $0.round == original }.count, 1,
                       "Delayed presentation must not invent another initialization start")
        XCTAssertLessThanOrEqual(log.events.count, ReadLifecycleLog.maximumEvents)
    }

    private func visibility(wasDrawn: Bool = true, windowVisible: Bool = true,
                            windowUnoccluded: Bool = true, windowMiniaturized: Bool = false,
                            viewHidden: Bool = false, valueFullyVisible: Bool = true) -> ResultVisibility {
        ResultVisibility(wasDrawn: wasDrawn, windowVisible: windowVisible,
            windowUnoccluded: windowUnoccluded, windowMiniaturized: windowMiniaturized,
            viewHidden: viewHidden, valueFullyVisible: valueFullyVisible)
    }
}
