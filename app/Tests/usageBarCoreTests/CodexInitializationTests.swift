import XCTest
import CryptoKit
@testable import usageBarCore
@testable import usageBarProviders

final class CodexInitializationTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-init-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @discardableResult
    private func write(_ home: URL, id: String, hour: String, amount: Int, parent: String? = nil) throws -> URL {
        let fork = parent.map { ",\"forked_from_id\":\"\($0)\"" } ?? ""
        let text = """
        {"type":"session_meta","payload":{"id":"\(id)","source":"cli"\(fork)}}
        {"type":"turn_context","payload":{"model":"test-model"}}
        {"type":"event_msg","timestamp":"2026-10-03T\(hour):00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(amount),"output_tokens":0},"last_token_usage":{"input_tokens":\(amount),"output_tokens":0}}}}
        """
        let url = home.appendingPathComponent("sessions/rollout-2026-10-03T\(hour)-00-00-\(id).jsonl")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private final class StopAtSecondFile: @unchecked Sendable {
        var context: ScanContext?
        func observe(_ progress: ScanProgress) {
            if progress.committedUnits == 1 && progress.stage == .reading { context?.cancel() }
        }
    }

    func testStoppedScanKeepsCompletedGroupAndRecoversItsParseFromDisk() async throws {
        let home = try root()
        try write(home, id: "first", hour: "01", amount: 10)
        try write(home, id: "second", hour: "02", amount: 20)
        let checkpoints = home.appendingPathComponent("checkpoints")
        let ledger = FileMtimeCache()
        let hook = StopAtSecondFile()
        let context = ScanContext(providerID: "codex", onUpdate: { hook.observe($0) })
        hook.context = context
        let provider = CodexProvider(codexHome: home, cache: ledger,
                                    detailScanner: CodexDetailScanner(checkpointDirectory: checkpoints),
                                    checkpointDirectory: checkpoints)
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("Expected the second source read to stop")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cancelled) }
        let confirmedMain = await ledger.allEntries().flatMap(\.records).reduce(0) { $0 + $1.token }
        let confirmedDetail = await ledger.details(forProvider: "codex").reduce(0) { $0 + $1.tokens.total }
        XCTAssertEqual(confirmedMain, 10, "Stopping another group must retain previously committed usable results")
        XCTAssertEqual(confirmedDetail, 10)
        XCTAssertEqual(context.snapshot().committedUnits, 1)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(at: checkpoints,
                                            includingPropertiesForKeys: nil).isEmpty)

        let restoredLedger = FileMtimeCache()
        let restoredContext = ScanContext(providerID: "codex")
        let restarted = CodexProvider(codexHome: home, cache: restoredLedger,
                                     detailScanner: CodexDetailScanner(checkpointDirectory: checkpoints),
                                     checkpointDirectory: checkpoints)
        let rows = try await ScanContext.$current.withValue(restoredContext) { try await restarted.fetchDailyRecords() }
        XCTAssertEqual(rows.reduce(0) { $0 + $1.token }, 30)
        XCTAssertGreaterThanOrEqual(restoredContext.snapshot().cacheHits, 1, "A new reader must reuse disk checkpoint output")
        let details = await restoredLedger.details(forProvider: "codex")
        XCTAssertEqual(details.reduce(0) { $0 + $1.tokens.total }, 30)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func total(_ ledger: FileMtimeCache) async -> Int {
        await ledger.allEntries().flatMap(\.records).filter { $0.provider == "codex" }.reduce(0) { $0 + $1.token }
    }

    func testSharedParsePreservesDistinctMainAndDetailPredicatesAndModelOrder() async throws {
        let home = try root()
        let url = home.appendingPathComponent("sessions/rollout-2026-10-03T01-00-00-semantic.jsonl")
        let text = #"""
        {"type":"session_meta","payload":{"id":"semantic","source":"cli"}}
        {"type":"turn_context","payload":{"model":"model-a"}}
        {"type":"other","timestamp":"2026-10-03T01:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10}}}}
        {"type":"event_msg","timestamp":"2026-10-03T01:01:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20}}}}
        {"type":"event_msg","timestamp":"2026-10-03T01:02:00Z","payload":{"type":"token_\u0063ount","info":{"total_token_usage":{"input_tokens":30}}}}
        {"type":"event_msg","timestamp":"2026-10-03T01:03:00Z","note":"token_count","payload":{"type":"token_\u0063ount","info":{"total_token_usage":{"input_tokens":40}}}}
        {"type":"turn_context","payload":{"model":"model-b"}}
        {"type":"event_msg","timestamp":"2026-10-03T01:04:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50}}}}
        """#
        try text.write(to: url, atomically: true, encoding: .utf8)
        let scanner = CodexDetailScanner()
        let provider = CodexProvider(codexHome: home, cache: FileMtimeCache(), detailScanner: scanner)
        let old = try provider.parseRawEvents(url: url)
        let combined = try await scanner.mainEvents(url: url)
        XCTAssertEqual(combined.map(\.total), old.map(\.total))
        XCTAssertEqual(combined.map(\.ts), old.map(\.ts))
        XCTAssertEqual(combined.map(\.total.total), [10, 20, 40, 50])
        let details = try await scanner.allDetails(providerId: "codex", root: home.appendingPathComponent("sessions"))
        XCTAssertEqual(details.first { $0.model == "model-a" }?.tokens.total, 40)
        XCTAssertEqual(details.first { $0.model == "model-b" }?.tokens.total, 10)
    }

    func testMainEventsRejectsCachedParseAfterSameSizeAndTimeAtomicReplacement() async throws {
        let home = try root()
        let source = try write(home, id: "replacement", hour: "01", amount: 100)
        let fixedModificationTime = Date(timeIntervalSince1970: 1_760_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixedModificationTime], ofItemAtPath: source.path)
        let before = try ScanFileSnapshot.capture(at: source)
        let scanner = CodexDetailScanner(checkpointDirectory: home.appendingPathComponent("checkpoints"))
        let original = try await scanner.mainEvents(url: source)
        XCTAssertEqual(original.map(\.total.total), [100])

        try write(home, id: "replacement", hour: "01", amount: 200)
        try FileManager.default.setAttributes([.modificationDate: fixedModificationTime], ofItemAtPath: source.path)
        let after = try ScanFileSnapshot.capture(at: source)
        XCTAssertEqual(after.mtime, before.mtime)
        XCTAssertEqual(after.size, before.size)
        XCTAssertNotEqual(after, before, "The atomic replacement must have a new file identity")
        let replacement = try await scanner.mainEvents(url: source)
        XCTAssertEqual(replacement.map(\.total.total), [200])
    }

    func testForkRefreshUsesReplacementFileDespiteSameSizeAndModificationTime() async throws {
        let home = try root()
        try write(home, id: "parent", hour: "01", amount: 100)
        let source = try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        let fixedModificationTime = Date(timeIntervalSince1970: 1_760_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixedModificationTime], ofItemAtPath: source.path)
        let before = try ScanFileSnapshot.capture(at: source)
        let ledger = FileMtimeCache()
        let scanner = CodexDetailScanner(checkpointDirectory: home.appendingPathComponent("checkpoints"))
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: scanner)
        _ = try await provider.fetchDailyRecords()
        let initial = await total(ledger)
        XCTAssertEqual(initial, 150)

        try write(home, id: "child", hour: "02", amount: 250, parent: "parent")
        try FileManager.default.setAttributes([.modificationDate: fixedModificationTime], ofItemAtPath: source.path)
        let after = try ScanFileSnapshot.capture(at: source)
        XCTAssertEqual(after.mtime, before.mtime)
        XCTAssertEqual(after.size, before.size)
        XCTAssertNotEqual(after, before)
        let context = ScanContext(providerID: "codex")
        _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
        let current = await total(ledger)
        let details = await ledger.details(forProvider: "codex")
        XCTAssertEqual(current, 250)
        XCTAssertEqual(details.reduce(0) { $0 + $1.tokens.total }, 250)
    }

    func testBadIndependentFileDoesNotPreventGoodSessionFromBeingDisplayed() async throws {
        let home = try root()
        let bad = try write(home, id: "bad", hour: "01", amount: 999)
        try append("\n{unfinished", to: bad)
        try write(home, id: "good", hour: "02", amount: 20)
        let ledger = FileMtimeCache()
        let context = ScanContext(providerID: "codex")
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("Partial success must not be reported as a complete read")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .malformedData) }
        let value = await total(ledger)
        let details = await ledger.details(forProvider: "codex")
        XCTAssertEqual(value, 20)
        XCTAssertEqual(details.reduce(0) { $0 + $1.tokens.total }, 20)
        XCTAssertEqual(Set(details.map(\.sessionId)), ["good"])
        XCTAssertTrue(context.snapshot().warnings.contains(.malformedData))
        XCTAssertEqual(context.snapshot().committedUnits, 1)
        let marker = await ledger.entry(forPath: CodexProvider.ledgerAlgoMarkerPath(sessionsDir: home.appendingPathComponent("sessions")))
        XCTAssertNil(marker, "A partial initial read cannot finish ledger migration")
    }

    func testBadParentCannotMakeItsChildReplayCountAsNewUsage() async throws {
        let home = try root()
        let parent = try write(home, id: "parent", hour: "01", amount: 100)
        try append("\n{unfinished", to: parent)
        try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 30)
        let ledger = FileMtimeCache()
        let context = ScanContext(providerID: "codex")
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("Bad parent must mark this read incomplete")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .malformedData) }
        let value = await total(ledger)
        let details = await ledger.details(forProvider: "codex")
        XCTAssertEqual(value, 30)
        XCTAssertEqual(details.reduce(0) { $0 + $1.tokens.total }, 30)
        XCTAssertFalse(details.contains { $0.sessionId == "child" })
    }

    func testCorruptParentHeaderStillKeepsItsReadableChildInTheFailedGroup() async throws {
        let home = try root()
        let parent = try write(home, id: "parent", hour: "01", amount: 100)
        try "{broken-header\n".write(to: parent, atomically: true, encoding: .utf8)
        try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 30)
        let ledger = FileMtimeCache()
        let context = ScanContext(providerID: "codex")
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("Parent header corruption must not turn its child into an independent session")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .malformedData) }
        let value = await total(ledger)
        XCTAssertEqual(value, 30)
    }

    func testFailedInheritanceGroupRetainsItsOldTotalsAndDetailsWhileGoodGroupUpdates() async throws {
        let home = try root()
        try write(home, id: "parent", hour: "01", amount: 100)
        try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 10)
        let ledger = FileMtimeCache()
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        _ = try await provider.fetchDailyRecords()
        let before = await ledger.details(forProvider: "codex").filter { $0.sessionId != "independent" }
        let parent = try write(home, id: "parent", hour: "01", amount: 120)
        try append("\n{unfinished", to: parent)
        try write(home, id: "child", hour: "02", amount: 190, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 30)
        let context = ScanContext(providerID: "codex")
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("One group remains incomplete")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .malformedData) }
        let value = await total(ledger)
        let after = await ledger.details(forProvider: "codex")
        XCTAssertEqual(value, 180)
        XCTAssertEqual(after.reduce(0) { $0 + $1.tokens.total }, 180)
        XCTAssertEqual(after.filter { $0.sessionId != "independent" }.sorted { $0.sessionId < $1.sessionId },
                       before.sorted { $0.sessionId < $1.sessionId })
    }

    private final class ChangeDuringAggregation: @unchecked Sendable {
        let source: URL
        var changed = false
        var error: Error?
        init(source: URL) { self.source = source }
        func observe(_ progress: ScanProgress) {
            guard !changed, progress.stage == .aggregating, progress.completedFiles > 0 else { return }
            changed = true
            do {
                let handle = try FileHandle(forWritingTo: source)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("\n{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"synthetic change\"}}".utf8))
            } catch { self.error = error }
        }
    }

    func testChangedSourceRejectsItsEntireGroupButNotAnIndependentGroup() async throws {
        let home = try root()
        try write(home, id: "parent", hour: "01", amount: 100)
        try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        let ledger = FileMtimeCache()
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        _ = try await provider.fetchDailyRecords()
        let parent = try write(home, id: "parent", hour: "01", amount: 120)
        try write(home, id: "child", hour: "02", amount: 190, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 30)
        let hook = ChangeDuringAggregation(source: parent)
        let context = ScanContext(providerID: "codex", onUpdate: { hook.observe($0) })
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("Changed group must not replace its confirmed history")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .sourceChanged) }
        XCTAssertTrue(hook.changed)
        XCTAssertNil(hook.error)
        let value = await total(ledger)
        let details = await ledger.details(forProvider: "codex")
        XCTAssertEqual(value, 180)
        XCTAssertEqual(details.reduce(0) { $0 + $1.tokens.total }, 180)
        XCTAssertTrue(context.snapshot().warnings.contains(.sourceChanged))
    }

    /// Explicitly opted-in, release-mode, production-path baseline with isolated destinations.
    private final class PhaseTimes: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: [String: TimeInterval] = [:]
        func add(_ phase: String, _ duration: TimeInterval) { lock.withLock { seconds[phase, default: 0] += duration } }
        func snapshot() -> [String: TimeInterval] { lock.withLock { seconds } }
    }

    func testProductionPathReleaseProfile() async throws {
        guard ProcessInfo.processInfo.environment["USAGEBAR_CODEX_PROFILE"] == "1",
              UsageRuntime.isIsolated, !UsageRuntime.allowsNetwork else { throw XCTSkip("Explicit isolated profile required") }
        #if DEBUG
        throw XCTSkip("Performance profiles require release mode")
        #else
        let home = UsageRuntime.sourceHomeDirectory.appendingPathComponent(".codex")
        let files = try CodexRolloutFiles.list(sessionsDir: home.appendingPathComponent("sessions"))
        for run in 1...3 {
            let state = UsageRuntime.stateDirectory.appendingPathComponent("codex-profile-\(run)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: state) }
            let checkpointDirectory = state.appendingPathComponent("checkpoints")
            let ledger = FileMtimeCache(persistenceURL: state.appendingPathComponent("ledger.json"), automaticallySaves: true)
            let phases = PhaseTimes()
            let provider = CodexProvider(codexHome: home, cache: ledger,
                detailScanner: CodexDetailScanner(checkpointDirectory: checkpointDirectory),
                checkpointDirectory: checkpointDirectory, onTiming: { phases.add($0, $1) })
            let context = ScanContext(providerID: "codex")
            let start = ProcessInfo.processInfo.systemUptime
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            let readSeconds = ProcessInfo.processInfo.systemUptime - start
            let saveStart = ProcessInfo.processInfo.systemUptime
            _ = await ledger.saveToDisk()
            let saveSeconds = ProcessInfo.processInfo.systemUptime - saveStart
            let phaseText = phases.snapshot().sorted { $0.key < $1.key }
                .map { String(format: "%@=%.6f", $0.key, $0.value) }.joined(separator: " ")
            print(String(format: "[codex-profile] run=%d seconds=%.6f final_save=%.6f files=%d %@",
                         run, readSeconds, saveSeconds, files.count, phaseText))
        }
        #endif
    }

    func testProductionSharedParseParity() async throws {
        guard ProcessInfo.processInfo.environment["USAGEBAR_CODEX_PROFILE"] == "1",
              UsageRuntime.isIsolated, !UsageRuntime.allowsNetwork else { throw XCTSkip("Explicit isolated parity opt-in required") }
        #if DEBUG
        throw XCTSkip("Real-input parity requires the release test run")
        #else
        let home = UsageRuntime.sourceHomeDirectory.appendingPathComponent(".codex")
        let files = try CodexRolloutFiles.list(sessionsDir: home.appendingPathComponent("sessions"))
        func digest(_ shared: Bool) async throws -> [Data] {
            let ledger = FileMtimeCache()
            let provider = CodexProvider(codexHome: home, cache: ledger,
                detailScanner: CodexDetailScanner(), sharesFileParsing: shared)
            let context = ScanContext(providerID: "codex")
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            let entries = await ledger.allEntries()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            func hashed<T: Encodable>(_ rows: [T]) throws -> Data {
                let canonical = try rows.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.sorted()
                return Data(SHA256.hash(data: try encoder.encode(canonical)))
            }
            return [try hashed(entries.flatMap(\.records)), try hashed(entries.flatMap(\.details))]
        }
        let old = try await digest(false)
        let shared = try await digest(true)
        XCTAssertTrue(old == shared, "Shared parsing must exactly preserve all main and detail records")
        print("[codex-parity] files=\(files.count) identical=\(old == shared)")
        #endif
    }

    func testProductionPathReleaseBaseline() async throws {
        guard ProcessInfo.processInfo.environment["USAGEBAR_CODEX_BASELINE"] == "1",
              UsageRuntime.isIsolated else { throw XCTSkip("Requires explicit baseline opt-in and isolated runtime") }
        #if DEBUG
        throw XCTSkip("Performance baselines must use release mode")
        #else
        let home = UsageRuntime.sourceHomeDirectory.appendingPathComponent(".codex")
        let files = try CodexRolloutFiles.list(sessionsDir: home.appendingPathComponent("sessions"))
        for run in 1...3 {
            let context = ScanContext(providerID: "codex")
            let provider = CodexProvider(codexHome: home, cache: FileMtimeCache(),
                                         detailScanner: CodexDetailScanner())
            let start = Date()
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            print(String(format: "[production-baseline] provider=codex run=%d seconds=%.6f files=%d",
                         run, Date().timeIntervalSince(start), files.count))
        }
        #endif
    }
}
