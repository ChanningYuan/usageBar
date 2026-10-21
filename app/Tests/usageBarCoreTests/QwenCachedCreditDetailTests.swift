import Foundation
import XCTest
import usageBarCore
@testable import usageBarProviders

final class QwenCachedCreditDetailTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("usagebar-qwen-cached-detail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func event(_ session: String, at time: Date, token: Int) -> QwenWorkUsageEvent {
        QwenWorkUsageEvent(sessionId: session, requestId: UUID().uuidString,
            timestamp: time, date: DailyAggregator.dateString(for: time), model: "fixture-model",
            tokens: TokenBreakdown(input: token))
    }

    private func record(_ event: QwenWorkUsageEvent) -> FileDetailRecord {
        FileDetailRecord(provider: "qwen-work", date: event.date, sessionId: event.sessionId,
            title: "fixture-" + event.sessionId, model: event.model,
            lastActivity: event.timestamp, tokens: event.tokens)
    }

    private func seedBillings(_ store: QwenWorkBillingStore, at dates: [Date], costs: [Double]) async {
        await store.replace(origin: .billings, with: zip(dates, costs).enumerated().map { index, value in
            QwenWorkBillingRecord(amount: -value.1, createdAt: value.0,
                source: "fixture", detail: "fixture-\(index)", origin: .billings,
                serverId: "fixture-\(index)", type: "对话")
        })
    }

    func testCachedDecorationDoesNotReadSourcesAndKeepsZeroTokenCreditsAfterRestart() async throws {
        let root = try workspace()
        let contextURL = root.appendingPathComponent("credit-context.json")
        let billing = QwenWorkBillingStore(fileURL: root.appendingPathComponent("billing.json"))
        let source = root.appendingPathComponent("source-blocked")
        // A regular file where a source directory is expected would fail a real enumeration.
        try Data("not-a-directory".utf8).write(to: source)
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let positive = event("positive", at: at, token: 100)
        let zero = event("zero", at: at.addingTimeInterval(600), token: 0)
        await seedBillings(billing, at: [at, zero.timestamp], costs: [1.25, 2.5])
        let first = QwenWorkDetailScanner(sessionsRoot: source, projectsRoot: source,
            databasePath: source.path, billingStore: billing, creditContextURL: contextURL)
        try await first.confirmCreditContext(events: [positive, zero], details: [record(positive), record(zero)])
        let ledgerDetails = [record(positive)]
        let base = LedgerDetailAggregator.aggregate(providerId: "qwen-work", details: ledgerDetails,
            window: .all, costUnavailable: true)
        let restarted = QwenWorkDetailScanner(sessionsRoot: source, projectsRoot: source,
            databasePath: source.path, billingStore: billing, creditContextURL: contextURL)
        let context = ScanContext(providerID: "qwen-work")
        let decorated = try await ScanContext.$current.withValue(context) {
            try await restarted.decorateWithCachedCredits(base, ledgerDetails: ledgerDetails, window: .all)
        }
        XCTAssertEqual(decorated.tokens, base.tokens)
        XCTAssertEqual(decorated.models, base.models)
        XCTAssertEqual(decorated.sessions.reduce(0) { $0 + $1.tokens.total }, 100)
        XCTAssertEqual(decorated.cost, 3.75, accuracy: 0.000001)
        XCTAssertEqual(decorated.sessions.first { $0.sessionId == "zero" }?.tokens.total, 0)
        XCTAssertEqual(decorated.sessions.first { $0.sessionId == "zero" }?.cost, 2.5)
        XCTAssertEqual(decorated.sessions.first { $0.sessionId == "zero" }?.title, "fixture-zero")
        XCTAssertEqual(context.snapshot().totalFiles, 0)
        XCTAssertEqual(context.snapshot().bytesRead, 0)
    }

    func testMainRefreshPersistsCreditContextBeforeSourcesAreRemoved() async throws {
        let root = try workspace()
        let sessionsRoot = root.appendingPathComponent("sessions")
        let projectsRoot = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        let contextURL = root.appendingPathComponent("credit-context.json")
        let billing = QwenWorkBillingStore(fileURL: root.appendingPathComponent("billing.json"))
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let positive = event("positive", at: at, token: 88)
        let zero = event("zero", at: at.addingTimeInterval(600), token: 0)
        let formatter = ISO8601DateFormatter()
        for item in [positive, zero] {
            let directory = sessionsRoot.appendingPathComponent(item.sessionId).appendingPathComponent("segments")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "model.response.completed", "request_id": item.requestId,
                "ts": formatter.string(from: item.timestamp),
                "data": ["model": item.model, "input_tokens": item.tokens.input, "output_tokens": 0]
            ])
            try data.write(to: directory.appendingPathComponent("segment.jsonl"))
        }
        await seedBillings(billing, at: [at, zero.timestamp], costs: [1, 2])
        let ledger = FileMtimeCache()
        let scanner = QwenWorkDetailScanner(sessionsRoot: sessionsRoot, projectsRoot: projectsRoot,
            databasePath: nil, billingStore: billing, creditContextURL: contextURL)
        let provider = QwenWorkProvider(sessionsRoot: sessionsRoot, ledger: ledger, detailScanner: scanner)
        _ = try await provider.fetchDailyRecords()
        let details = await ledger.details(forProvider: "qwen-work")
        XCTAssertEqual(details.count, 1, "Zero-token activity must never manufacture a ledger token row")
        let base = LedgerDetailAggregator.aggregate(providerId: "qwen-work", details: details,
            window: .all, costUnavailable: true)
        try FileManager.default.removeItem(at: sessionsRoot)
        try FileManager.default.removeItem(at: projectsRoot)
        // A new scanner must recover context from usageBar's own cache, not from removed logs.
        let restarted = QwenWorkDetailScanner(sessionsRoot: sessionsRoot, projectsRoot: projectsRoot,
            databasePath: nil, billingStore: billing, creditContextURL: contextURL)
        let result = try await restarted.decorateWithCachedCredits(base, ledgerDetails: details, window: .all)
        XCTAssertEqual(result.tokens.total, 88)
        XCTAssertEqual(result.cost, 3)
        XCTAssertEqual(result.sessions.first { $0.sessionId == "zero" }?.cost, 2)
        XCTAssertEqual(result.sessions.first { $0.sessionId == "zero" }?.tokens.total, 0)
    }

    func testCachedDecorationKeepsHistoricalTokenSessionsAndUnmatchedCredits() async throws {
        let root = try workspace()
        let billing = QwenWorkBillingStore(fileURL: root.appendingPathComponent("billing.json"))
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let old = event("history", at: at, token: 77)
        await seedBillings(billing, at: [at, at.addingTimeInterval(1000)], costs: [1, 3])
        let scanner = QwenWorkDetailScanner(sessionsRoot: root.appendingPathComponent("missing"),
            projectsRoot: root.appendingPathComponent("missing"), databasePath: nil, billingStore: billing)
        let details = [record(old)]
        let base = LedgerDetailAggregator.aggregate(providerId: "qwen-work", details: details,
            window: .all, costUnavailable: true)
        let result = try await scanner.decorateWithCachedCredits(base, ledgerDetails: details, window: .all)
        XCTAssertEqual(result.tokens.total, 77)
        XCTAssertEqual(result.sessions.count, 1)
        XCTAssertEqual(result.sessions[0].tokens.total, 77)
        XCTAssertEqual(result.sessions[0].cost, 1)
        XCTAssertEqual(result.cost, 4, "Unmatched billing stays in the total; it must not be invented as a session charge")
        XCTAssertNotNil(result.costSyncedAt)
    }

    func testCachedDecorationWithOnlyZeroTokenActivityStillDisplaysBilledSession() async throws {
        let root = try workspace()
        let billing = QwenWorkBillingStore(fileURL: root.appendingPathComponent("billing.json"))
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let zero = event("zero-only", at: at, token: 0)
        await seedBillings(billing, at: [at], costs: [2])
        let scanner = QwenWorkDetailScanner(sessionsRoot: root.appendingPathComponent("missing"),
            projectsRoot: root.appendingPathComponent("missing"), databasePath: nil, billingStore: billing)
        try await scanner.confirmCreditContext(events: [zero], details: [record(zero)])
        let result = try await scanner.decorateWithCachedCredits(
            .empty(providerId: "qwen-work", windowId: TimeWindow.all.id), ledgerDetails: [], window: .all)
        XCTAssertEqual(result.tokens.total, 0)
        XCTAssertEqual(result.cost, 2)
        XCTAssertEqual(result.sessions.count, 1)
        XCTAssertEqual(result.sessions[0].sessionId, "zero-only")
    }

    func testCachedDecorationHonorsCancellationBeforeReadingAnything() async throws {
        let root = try workspace()
        let scanner = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root, databasePath: nil,
            billingStore: QwenWorkBillingStore(fileURL: root.appendingPathComponent("billing.json")))
        let context = ScanContext(providerID: "qwen-work")
        context.cancel()
        do {
            _ = try await ScanContext.$current.withValue(context) {
                try await scanner.decorateWithCachedCredits(
                    .empty(providerId: "qwen-work", windowId: TimeWindow.all.id), ledgerDetails: [], window: .all)
            }
            XCTFail("A stopped detail task must not return a new result")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cancelled) }
    }

    func testCorruptCreditContextIsReportedWithoutOverwritingIt() async throws {
        let root = try workspace()
        let file = root.appendingPathComponent("credit-context.json")
        let original = Data("malformed-context".utf8)
        try original.write(to: file)
        let scanner = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root, databasePath: nil,
            billingStore: QwenWorkBillingStore(fileURL: root.appendingPathComponent("billing.json")),
            creditContextURL: file)
        do {
            _ = try await scanner.decorateWithCachedCredits(
                .empty(providerId: "qwen-work", windowId: TimeWindow.all.id), ledgerDetails: [], window: .all)
            XCTFail("Invalid context cannot silently become an empty match set")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheUnreadable) }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCorruptBillingCacheIsReportedAndCannotBeReplacedWithPartialHistory() async throws {
        let root = try workspace()
        let file = root.appendingPathComponent("billing.json")
        let original = Data("malformed-billing-cache".utf8)
        try original.write(to: file)
        let billing = QwenWorkBillingStore(fileURL: file)
        let scanner = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root,
            databasePath: nil, billingStore: billing)
        do {
            _ = try await scanner.decorateWithCachedCredits(
                .empty(providerId: "qwen-work", windowId: TimeWindow.all.id), ledgerDetails: [], window: .all)
            XCTFail("Unreadable credits must not become a successful zero")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheUnreadable) }
        await seedBillings(billing, at: [Date()], costs: [4])
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testIncompatibleBillingCacheIsReportedAndPreserved() async throws {
        let root = try workspace()
        let file = root.appendingPathComponent("billing.json")
        let seed = QwenWorkBillingStore(fileURL: file)
        await seedBillings(seed, at: [Date()], costs: [3])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["version"] = 999
        let original = try JSONSerialization.data(withJSONObject: json)
        try original.write(to: file)
        let billing = QwenWorkBillingStore(fileURL: file)
        do {
            _ = try await billing.cachedHistoryForDetail()
            XCTFail("An unknown cache version must not be used or discarded silently")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheIncompatible) }
        await seedBillings(billing, at: [Date()], costs: [5])
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testMissingBillingCacheIsUnavailableNotAnIOFailure() async throws {
        let root = try workspace()
        let billing = QwenWorkBillingStore(fileURL: root.appendingPathComponent("missing-billing.json"))
        let history = try await billing.cachedHistoryForDetail()
        XCTAssertTrue(history.ledger.isEmpty)
        XCTAssertFalse(history.isAvailable)
        XCTAssertNil(history.lastSyncAt)
    }

    func testEmptyMainRefreshDoesNotWriteUnwritableAuxiliaryState() async throws {
        let root = try workspace()
        let state = root.appendingPathComponent("read-only-state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path) }
        XCTAssertFalse(FileManager.default.isWritableFile(atPath: state.path))
        let file = state.appendingPathComponent("credit-context.json")
        let missing = root.appendingPathComponent("missing-source")
        let scanner = QwenWorkDetailScanner(sessionsRoot: missing, projectsRoot: missing,
            databasePath: nil, creditContextURL: file)
        let provider = QwenWorkProvider(sessionsRoot: missing, ledger: FileMtimeCache(), detailScanner: scanner)
        let records = try await provider.fetchDailyRecords()
        XCTAssertTrue(records.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testEmptyConfirmationStillChecksCancellationAndArrayConsistency() async throws {
        let root = try workspace()
        let scanner = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root, databasePath: nil)
        let context = ScanContext(providerID: "qwen-work")
        context.cancel()
        do {
            try await ScanContext.$current.withValue(context) {
                try await scanner.confirmCreditContext(events: [], details: [])
            }
            XCTFail("Empty input must still honor a stopped task")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cancelled) }
        do {
            try await scanner.confirmCreditContext(events: [], details: [record(event("mismatch", at: Date(), token: 1))])
            XCTFail("Empty input is not a reason to accept mismatched arguments")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .unsupportedFormat) }
    }

    func testUnchangedConfirmationDoesNotRewriteReadOnlyContext() async throws {
        let root = try workspace()
        let state = root.appendingPathComponent("state")
        let file = state.appendingPathComponent("credit-context.json")
        let first = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root,
            databasePath: nil, creditContextURL: file)
        let usage = event("session", at: Date(timeIntervalSince1970: 1_790_000_000), token: 1)
        try await first.confirmCreditContext(events: [usage], details: [record(usage)])
        let original = try Data(contentsOf: file)
        let before = try ScanFileSnapshot.capture(at: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path) }
        XCTAssertFalse(FileManager.default.isWritableFile(atPath: state.path))
        let restarted = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root,
            databasePath: nil, creditContextURL: file)
        try await restarted.confirmCreditContext(events: [usage], details: [record(usage)])
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try ScanFileSnapshot.capture(at: file), before)
    }

    func testZeroTokenEventStillRequiresWritableConfirmationState() async throws {
        let root = try workspace()
        let state = root.appendingPathComponent("read-only-state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path) }
        XCTAssertFalse(FileManager.default.isWritableFile(atPath: state.path))
        let scanner = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root, databasePath: nil,
            creditContextURL: state.appendingPathComponent("credit-context.json"))
        let zero = event("zero", at: Date(), token: 0)
        do {
            try await scanner.confirmCreditContext(events: [zero], details: [record(zero)])
            XCTFail("Zero tokens still represent real activity and must not bypass persistence")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .saveFailed) }
    }

    func testNonemptyConfirmationReportsCorruptContextWithoutReplacingIt() async throws {
        let root = try workspace()
        let file = root.appendingPathComponent("credit-context.json")
        let original = Data("corrupt-context".utf8)
        try original.write(to: file)
        let scanner = QwenWorkDetailScanner(sessionsRoot: root, projectsRoot: root, databasePath: nil,
            creditContextURL: file)
        let usage = event("new", at: Date(), token: 5)
        do {
            try await scanner.confirmCreditContext(events: [usage], details: [record(usage)])
            XCTFail("Real new activity cannot erase a corrupt historical context")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheUnreadable) }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}
