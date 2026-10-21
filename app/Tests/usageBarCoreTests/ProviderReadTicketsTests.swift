import XCTest
@testable import usageBarCore

final class ProviderReadTicketsTests: XCTestCase {
    func testSameProviderRequestsMergeWhileOneReadIsActive() throws {
        var tickets = ProviderReadTickets()
        let first = try XCTUnwrap(tickets.begin("codex"))
        XCTAssertNil(tickets.begin("codex"))
        XCTAssertEqual(tickets.mergedCount, 1)
        XCTAssertEqual(tickets.activeIDs, ["codex"])
        XCTAssertTrue(tickets.isCurrent("codex", ticket: first))
    }

    func testSlowProviderDoesNotBlockRetryOfAnotherProvider() throws {
        var tickets = ProviderReadTickets()
        let slow = try XCTUnwrap(tickets.begin("codex"))
        let stopped = try XCTUnwrap(tickets.begin("workbuddy"))
        XCTAssertTrue(tickets.finish("workbuddy", ticket: stopped))
        let retry = try XCTUnwrap(tickets.begin("workbuddy"))
        XCTAssertNotEqual(stopped, retry)
        XCTAssertTrue(tickets.isCurrent("codex", ticket: slow))
        XCTAssertTrue(tickets.isCurrent("workbuddy", ticket: retry))
        XCTAssertEqual(tickets.activeIDs, ["codex", "workbuddy"])
    }

    func testStaleCompletionCannotReleaseNewerRead() throws {
        var tickets = ProviderReadTickets()
        let old = try XCTUnwrap(tickets.begin("cursor"))
        XCTAssertTrue(tickets.finish("cursor", ticket: old))
        let current = try XCTUnwrap(tickets.begin("cursor"))
        XCTAssertFalse(tickets.isCurrent("cursor", ticket: old))
        XCTAssertFalse(tickets.finish("cursor", ticket: old))
        XCTAssertTrue(tickets.isCurrent("cursor", ticket: current))
        XCTAssertEqual(tickets.activeIDs, ["cursor"])
    }

    func testLocalAndNetworkPhasesRetainSameOwnershipUntilActualEnd() throws {
        var tickets = ProviderReadTickets()
        let ticket = try XCTUnwrap(tickets.begin("cursor"))
        // Local parsing finishes, but the orchestrator intentionally retains the ticket
        // while the same read fetches and ingests its network results.
        XCTAssertTrue(tickets.isCurrent("cursor", ticket: ticket))
        XCTAssertNil(tickets.begin("cursor"))
        XCTAssertTrue(tickets.finish("cursor", ticket: ticket))
        XCTAssertFalse(tickets.isCurrent("cursor", ticket: ticket))
        XCTAssertNotNil(tickets.begin("cursor"))
    }

    func testTicketCannotCompleteADifferentProvider() throws {
        var tickets = ProviderReadTickets()
        let codex = try XCTUnwrap(tickets.begin("codex"))
        let cursor = try XCTUnwrap(tickets.begin("cursor"))
        XCTAssertFalse(tickets.finish("cursor", ticket: codex))
        XCTAssertFalse(tickets.isCurrent("codex", ticket: cursor))
        XCTAssertEqual(tickets.activeIDs, ["codex", "cursor"])
    }

    func testCompletionIsIdempotentAndDoesNotInflateMergeCount() throws {
        var tickets = ProviderReadTickets()
        let ticket = try XCTUnwrap(tickets.begin("codex"))
        XCTAssertTrue(tickets.finish("codex", ticket: ticket))
        XCTAssertFalse(tickets.finish("codex", ticket: ticket))
        XCTAssertTrue(tickets.activeIDs.isEmpty)
        XCTAssertEqual(tickets.mergedCount, 0)
    }

    func testOrdinaryDuplicateDoesNotScheduleAnotherRead() throws {
        var tickets = ProviderReadTickets()
        let ticket = try XCTUnwrap(tickets.begin("doubao-work"))
        XCTAssertNil(tickets.begin("doubao-work"))
        XCTAssertFalse(tickets.retryAfterStop("doubao-work", forceAccountRead: true, trigger: .account))
        XCTAssertTrue(tickets.finish("doubao-work", ticket: ticket))
        XCTAssertNil(tickets.takeRetryAfterFinish("doubao-work"))
    }

    func testStopThenReenableQueuesExactlyOneReadAfterAcknowledgement() throws {
        var tickets = ProviderReadTickets()
        let old = try XCTUnwrap(tickets.begin("doubao-work"))
        tickets.markStopping("doubao-work")
        XCTAssertTrue(tickets.retryAfterStop("doubao-work", forceAccountRead: true, trigger: .account))
        XCTAssertTrue(tickets.retryAfterStop("doubao-work", forceAccountRead: false, trigger: .account))
        XCTAssertNil(tickets.takeRetryAfterFinish("doubao-work"), "No overlap while the stopped task still owns its ticket")
        XCTAssertTrue(tickets.finish("doubao-work", ticket: old))
        let retry = try XCTUnwrap(tickets.takeRetryAfterFinish("doubao-work"))
        XCTAssertTrue(retry.forceAccountRead)
        XCTAssertEqual(retry.trigger, .account)
        XCTAssertNil(tickets.takeRetryAfterFinish("doubao-work"))
        XCTAssertNotEqual(try XCTUnwrap(tickets.begin("doubao-work")), old)
    }

    func testSecondRevocationDiscardsQueuedReenable() throws {
        var tickets = ProviderReadTickets()
        let ticket = try XCTUnwrap(tickets.begin("doubao-work"))
        tickets.markStopping("doubao-work")
        tickets.retryAfterStop("doubao-work", forceAccountRead: true, trigger: .account)
        tickets.discardRetry("doubao-work")
        XCTAssertTrue(tickets.finish("doubao-work", ticket: ticket))
        XCTAssertNil(tickets.takeRetryAfterFinish("doubao-work"))
    }

    func testOldCompletionCannotReleaseOrDrainNewStoppedRead() throws {
        var tickets = ProviderReadTickets()
        let old = try XCTUnwrap(tickets.begin("doubao-work"))
        XCTAssertTrue(tickets.finish("doubao-work", ticket: old))
        let current = try XCTUnwrap(tickets.begin("doubao-work"))
        tickets.markStopping("doubao-work")
        tickets.retryAfterStop("doubao-work", forceAccountRead: true, trigger: .account)
        XCTAssertFalse(tickets.finish("doubao-work", ticket: old))
        XCTAssertNil(tickets.takeRetryAfterFinish("doubao-work"))
        XCTAssertTrue(tickets.finish("doubao-work", ticket: current))
        XCTAssertNotNil(tickets.takeRetryAfterFinish("doubao-work"))
    }
}
