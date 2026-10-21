import Foundation
import XCTest
import usageBarCore

/// Proof-only prototype, deliberately confined to this test file.
///
/// The proposed production change was NOT applied: moving legacy synthetic detail rows can
/// rewrite persisted history, and requires a separate safety/authorization decision. This
/// prototype only receives synthetic values and uses memory-only FileMtimeCache instances.
/// Passing these tests proves the examples below, not that production migration is deployed
/// or authorized. No real log, production ledger, or provider refresh is opened here.
private enum WorkBuddyMigrationProof {
    static let legacyPath = "usagebar://detail-ledger/workbuddy"

    struct Plan {
        let entries: [FileCacheEntry]
        let removing: [String]
    }

    private struct RowIdentity: Hashable {
        let provider: String
        let source: String?
        let session: String
        let model: String
        let day: String
        let second: Int64
        let input: Int
        let output: Int
        let cacheCreate5m: Int
        let cacheCreate1h: Int
        let cacheRead: Int
        let reasoning: Int
        let cost: Double?

        init(_ row: FileDetailRecord) {
            provider = row.provider; source = row.source; session = row.sessionId
            model = row.model; day = row.date
            // Existing ledger dates were encoded at whole-second precision.
            second = Int64(floor(row.lastActivity.timeIntervalSince1970))
            input = row.input; output = row.output; cacheCreate5m = row.cacheCreate5m
            cacheCreate1h = row.cacheCreate1h; cacheRead = row.cacheRead
            reasoning = row.reasoning; cost = row.nativeCost
        }
    }

    /// Source identity is anchored by an existing per-path entry, never by title or amount.
    /// A newly discovered path cannot claim identically shaped historical detail rows.
    static func prepare(existing: [String: FileCacheEntry], parsed: [FileCacheEntry],
                        checkCancellation: () throws -> Void = {}) throws -> Plan {
        try checkCancellation()
        guard let legacy = existing[legacyPath] else { return Plan(entries: parsed, removing: []) }
        var remaining = legacy.details
        var migrated = false
        for entry in parsed {
            try checkCancellation()
            guard let prior = existing[entry.filePath], prior.details.isEmpty,
                  !prior.records.isEmpty else { continue }
            var candidates: [RowIdentity: [Int]] = [:]
            for (index, row) in remaining.enumerated() {
                try checkCancellation()
                candidates[RowIdentity(row), default: []].append(index)
            }
            var matched = Set<Int>()
            var matchedTokens: [String: Int] = [:]
            var matchedCached: [String: Int] = [:]
            for row in entry.details {
                try checkCancellation()
                let key = RowIdentity(row)
                guard let index = candidates[key]?.popLast() else { continue }
                matched.insert(index)
                matchedTokens[row.date, default: 0] += row.tokens.total
                matchedCached[row.date, default: 0] += row.tokens.cached
            }
            var priorTokens: [String: Int] = [:]
            var priorCached: [String: Int] = [:]
            for row in prior.records where row.provider == "workbuddy" {
                try checkCancellation()
                priorTokens[row.date, default: 0] += row.token
                priorCached[row.date, default: 0] += row.cachedToken
            }
            guard priorTokens == matchedTokens, priorCached == matchedCached else {
                throw ScanFailure.cacheIncompatible
            }
            remaining = remaining.enumerated().filter { !matched.contains($0.offset) }.map(\.element)
            migrated = true
        }
        try checkCancellation()
        guard migrated else { return Plan(entries: parsed, removing: []) }
        if remaining.isEmpty, legacy.records.isEmpty {
            return Plan(entries: parsed, removing: [legacyPath])
        }
        let residual = FileCacheEntry(filePath: legacy.filePath, mtime: legacy.mtime,
            size: remaining.count, records: legacy.records, details: remaining,
            qoderCredits: legacy.qoderCredits)
        return Plan(entries: parsed + [residual], removing: [])
    }
}

final class WorkBuddyMigrationSafetyProofTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)
    private let day = "2026-09-22"
    private func path(_ name: String) -> String { "/synthetic/workbuddy/\(name).jsonl" }

    private func row(_ session: String, input: Int, output: Int = 0, cached: Int = 0,
                     time: Date? = nil, title: String = "same-title", model: String = "auto",
                     source: String? = nil, cost: Double = 1) -> FileDetailRecord {
        FileDetailRecord(provider: "workbuddy", date: day, sessionId: session, title: title,
            model: model, lastActivity: time ?? at,
            tokens: TokenBreakdown(input: input, output: output, cacheRead: cached),
            source: source, nativeCost: cost)
    }

    private func source(_ name: String, rows: [FileDetailRecord], legacy: Bool = false) -> FileCacheEntry {
        FileCacheEntry(filePath: path(name), mtime: at, size: rows.count,
            records: [FileDailyRecord(provider: "workbuddy", date: day,
                token: rows.reduce(0) { $0 + $1.tokens.total },
                cachedToken: rows.reduce(0) { $0 + $1.tokens.cached })],
            details: legacy ? [] : rows)
    }

    private func oldLedger(_ sources: [(String, [FileDetailRecord])]) -> [String: FileCacheEntry] {
        var entries = Dictionary(uniqueKeysWithValues: sources.map { name, rows in
            let entry = source(name, rows: rows, legacy: true)
            return (entry.filePath, entry)
        })
        let details = sources.flatMap { $0.1 }
        entries[WorkBuddyMigrationProof.legacyPath] = FileCacheEntry(
            filePath: WorkBuddyMigrationProof.legacyPath, mtime: at, size: details.count,
            records: [], details: details)
        return entries
    }

    private func applied(_ plan: WorkBuddyMigrationProof.Plan,
                         to original: [String: FileCacheEntry]) -> [String: FileCacheEntry] {
        var result = original
        for path in plan.removing { result.removeValue(forKey: path) }
        for entry in plan.entries { result[entry.filePath] = entry }
        return result
    }

    private func assertTotals(_ entries: [String: FileCacheEntry], _ expected: Int,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(entries.values.flatMap(\.records).reduce(0) { $0 + $1.token }, expected, file: file, line: line)
        XCTAssertEqual(entries.values.flatMap(\.details).reduce(0) { $0 + $1.tokens.total }, expected, file: file, line: line)
    }

    func testABThenDeleteAKeepsItsLegacyHistoryWhileMovingBIntoPerFileEntry() throws {
        let a = row("session-a", input: 10, cached: 2)
        let b = row("session-b", input: 20, output: 3)
        let original = oldLedger([("A", [a]), ("B", [b])])
        // The simulated second refresh discovers only B. A is no longer a source file.
        let plan = try WorkBuddyMigrationProof.prepare(existing: original, parsed: [source("B", rows: [b])])
        let result = applied(plan, to: original)
        assertTotals(result, 35)
        XCTAssertEqual(result[path("A")], original[path("A")])
        XCTAssertEqual(result[path("B")]?.details, [b])
        XCTAssertEqual(result[WorkBuddyMigrationProof.legacyPath]?.details, [a])
        // A later B-only refresh must not claim the remaining historical row a second time.
        let again = try WorkBuddyMigrationProof.prepare(existing: result, parsed: [source("B", rows: [b])])
        XCTAssertEqual(applied(again, to: result), result)
    }

    func testIdenticalRowsUseMultiplicityInsteadOfDeletingAllMatchingHistory() throws {
        let identical = row("same-session", input: 10)
        let original = oldLedger([("A", [identical]), ("B", [identical])])
        let plan = try WorkBuddyMigrationProof.prepare(existing: original,
            parsed: [source("B", rows: [identical])])
        let result = applied(plan, to: original)
        assertTotals(result, 20)
        XCTAssertEqual(result[WorkBuddyMigrationProof.legacyPath]?.details.count, 1)
        XCTAssertEqual(result[path("B")]?.details.count, 1)
    }

    func testNewSourceCannotClaimIdenticalHistoricalRowFromDeletedSource() throws {
        let identical = row("same-session", input: 10)
        let original = oldLedger([("A", [identical])])
        let plan = try WorkBuddyMigrationProof.prepare(existing: original,
            parsed: [source("new-C", rows: [identical])])
        let result = applied(plan, to: original)
        assertTotals(result, 20)
        XCTAssertEqual(result[WorkBuddyMigrationProof.legacyPath], original[WorkBuddyMigrationProof.legacyPath])
    }

    func testLegacyWholeSecondTimestampMatchesFreshMillisecondTimestamp() throws {
        let old = row("session", input: 10, time: at)
        let fresh = row("session", input: 10, time: at.addingTimeInterval(0.875), title: "new-title")
        let original = oldLedger([("A", [old])])
        let plan = try WorkBuddyMigrationProof.prepare(existing: original, parsed: [source("A", rows: [fresh])])
        let result = applied(plan, to: original)
        assertTotals(result, 10)
        XCTAssertNil(result[WorkBuddyMigrationProof.legacyPath])
        XCTAssertEqual(result[path("A")]?.details.first?.lastActivity, fresh.lastActivity)
    }

    func testSameTotalButDifferentBreakdownOrIdentityCannotClaimLegacyRow() {
        let old = row("session-a", input: 10, cached: 2)
        let original = oldLedger([("A", [old])])
        let impostors = [
            row("session-a", input: 0, output: 10, cached: 2),
            row("session-b", input: 10, cached: 2),
            row("session-a", input: 10, cached: 2, model: "other-model"),
            row("session-a", input: 10, cached: 2, source: "other-source"),
            row("session-a", input: 10, cached: 2, cost: 2)
        ]
        for row in impostors {
            XCTAssertThrowsError(try WorkBuddyMigrationProof.prepare(existing: original,
                parsed: [source("A", rows: [row])])) {
                XCTAssertEqual(ScanFailure.classify($0), .cacheIncompatible)
            }
        }
    }

    func testPartialMatchRefusesMigrationAndKeepsOriginalLedgerUntouched() {
        let old1 = row("session-a", input: 10)
        let old2 = row("session-a", input: 20, time: at.addingTimeInterval(5))
        let original = oldLedger([("A", [old1, old2])])
        var stored = original
        do {
            let plan = try WorkBuddyMigrationProof.prepare(existing: original,
                parsed: [source("A", rows: [old1])])
            stored = applied(plan, to: stored)
            XCTFail("A partial amount match must never remove all old details")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheIncompatible) }
        XCTAssertEqual(stored, original)
    }

    func testCancellationDuringPreparationCannotPublishAHalfMigration() {
        let a = row("a", input: 10)
        let b = row("b", input: 20)
        let original = oldLedger([("A", [a]), ("B", [b])])
        var stored = original
        var checks = 0
        do {
            let plan = try WorkBuddyMigrationProof.prepare(existing: original,
                parsed: [source("A", rows: [a]), source("B", rows: [b])]) {
                checks += 1
                if checks == 5 { throw ScanFailure.cancelled }
            }
            stored = applied(plan, to: stored)
            XCTFail("Interrupted staging must not produce a plan")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cancelled) }
        XCTAssertEqual(stored, original)
    }

    func testCancelledAtomicMemoryCommitPreservesBothOriginalRepresentations() async throws {
        let a = row("a", input: 10)
        let b = row("b", input: 20)
        let original = oldLedger([("A", [a]), ("B", [b])])
        let ledger = FileMtimeCache() // No persistenceURL: cannot touch disk or formal history.
        _ = await ledger.storeBatch(Array(original.values))
        let plan = try WorkBuddyMigrationProof.prepare(existing: original,
            parsed: [source("A", rows: [a]), source("B", rows: [b])])
        let context = ScanContext(providerID: "workbuddy")
        context.cancel()
        let committed = await ScanContext.$current.withValue(context) {
            await ledger.storeBatch(plan.entries, removing: plan.removing)
        }
        XCTAssertFalse(committed)
        let after = await ledger.allEntries()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: after.map { ($0.filePath, $0) }), original)
    }
}
