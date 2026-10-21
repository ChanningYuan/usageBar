import Foundation
import SQLite3
import XCTest
import usageBarCore
@testable import usageBarProviders

/// Synthetic files only. These tests never read the user's installed tools or history.
final class ProviderReadSafetyTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("usagebar-read-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func database(_ sql: String) throws -> String {
        let path = try temporaryDirectory().appendingPathComponent("fixture?#.db").path
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        return path
    }

    func testClaudeMissingFileThrowsInsteadOfProducingEmptyDetails() throws {
        let missing = try temporaryDirectory().appendingPathComponent("missing.jsonl")
        XCTAssertThrowsError(try ClaudeDetailScanner.detailRecords(
            url: missing, providerId: "claude-code", attachSource: false))
        XCTAssertThrowsError(try ClaudeDetailScanner.index(url: missing))
    }

    func testWorkBuddyMissingFileThrowsInsteadOfProducingPartialDetails() throws {
        let missing = try temporaryDirectory().appendingPathComponent("missing.jsonl")
        XCTAssertThrowsError(try WorkBuddyDetailScanner.parse(url: missing))
    }

    func testCursorAndQwenMissingFileThrowsInsteadOfReportingNoUsage() throws {
        let missing = try temporaryDirectory().appendingPathComponent("missing.jsonl")
        XCTAssertThrowsError(try CursorDetailScanner.parse(mirrorPath: missing.path))
        XCTAssertThrowsError(try QwenWorkDetailScanner.parseTranscriptMeta(url: missing))
        XCTAssertThrowsError(try QoderCliSegmentSource.projectRoot(in: missing))
    }

    func testCancelledClaudeAndWorkBuddyReadsDoNotReturnSuccess() throws {
        let file = try temporaryDirectory().appendingPathComponent("empty.jsonl")
        try Data().write(to: file)
        let context = ScanContext(providerID: "synthetic")
        context.cancel()
        try ScanContext.$current.withValue(context) {
            XCTAssertThrowsError(try ClaudeDetailScanner.detailRecords(
                url: file, providerId: "claude-code", attachSource: true)) {
                XCTAssertEqual(ScanFailure.classify($0), .cancelled)
            }
            XCTAssertThrowsError(try WorkBuddyDetailScanner.parse(url: file)) {
                XCTAssertEqual(ScanFailure.classify($0), .cancelled)
            }
        }
    }

    func testSQLiteMissingTablesAreErrorsNotZeroUsage() throws {
        let path = try database("CREATE TABLE unrelated (id TEXT)")
        XCTAssertThrowsError(try QoderIdeDetailScanner.query(dbPath: path)) {
            XCTAssertEqual(ScanFailure.classify($0), .unsupportedFormat)
        }
        XCTAssertThrowsError(try OpenCodeDB.load(dbPath: path)) {
            XCTAssertEqual(ScanFailure.classify($0), .unsupportedFormat)
        }
    }

    func testSQLiteStepFailureDoesNotReturnRowsParsedBeforeIt() throws {
        let path = try database("""
            CREATE TABLE message (session_id TEXT, time_created INTEGER, data TEXT);
            CREATE TABLE session (id TEXT, title TEXT, parent_id TEXT);
            INSERT INTO message VALUES ('fixture', 1700000000000,
                '{"role":"assistant","modelID":"fixture","tokens":{"input":1,"output":2}}');
            INSERT INTO message VALUES ('fixture', 1700000000001, 'malformed-json');
            """)
        XCTAssertThrowsError(try OpenCodeDB.load(dbPath: path))
    }

    func testSQLitePathsWithURICharactersReadAsLiteralPaths() throws {
        let path = try database("CREATE TABLE fixture (value INTEGER); INSERT INTO fixture VALUES (42)")
        let value = try UsageSQLite.read(path: path) { db in
            let statement = try UsageSQLite.prepare("SELECT value FROM fixture", database: db)
            defer { sqlite3_finalize(statement) }
            XCTAssertTrue(try UsageSQLite.next(statement))
            return sqlite3_column_int(statement, 0)
        }
        XCTAssertEqual(value, 42)
    }

    func testSQLiteCancellationInterruptsWorkInsideOneStep() throws {
        let path = try database("CREATE TABLE fixture (value INTEGER)")
        let context = ScanContext(providerID: "synthetic")
        final class Counter {
            let context: ScanContext
            var count = 0
            init(_ context: ScanContext) { self.context = context }
        }
        let counter = Counter(context)
        try ScanContext.$current.withValue(context) {
            XCTAssertThrowsError(try UsageSQLite.read(path: path) { db in
                let opaque = Unmanaged.passUnretained(counter).toOpaque()
                let code = sqlite3_create_function_v2(db, "cancel_probe", 1, SQLITE_UTF8,
                    opaque, { callback, _, _ in
                        guard let callback, let opaque = sqlite3_user_data(callback) else { return }
                        let counter = Unmanaged<Counter>.fromOpaque(opaque).takeUnretainedValue()
                        counter.count += 1
                        if counter.count == 10 { counter.context.cancel() }
                        sqlite3_result_int(callback, 1)
                    }, nil, nil, nil)
                XCTAssertEqual(code, SQLITE_OK)
                let statement = try UsageSQLite.prepare("""
                    WITH RECURSIVE work(x) AS (
                        VALUES(1) UNION ALL SELECT x + 1 FROM work WHERE x < 100000
                    ) SELECT sum(cancel_probe(x)) FROM work
                    """, database: db)
                defer { sqlite3_finalize(statement) }
                return try UsageSQLite.next(statement)
            }) { error in
                XCTAssertEqual(ScanFailure.classify(error), .cancelled)
            }
        }
        XCTAssertGreaterThanOrEqual(counter.count, 10)
        XCTAssertLessThan(counter.count, 100_000, "Stopping must interrupt SQLite before it finishes the query")
    }

    func testSQLiteExclusiveWriterReturnsAnErrorInsteadOfWaitingForever() throws {
        let path = try database("CREATE TABLE fixture (value INTEGER)")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
        let db = try XCTUnwrap(writer)
        defer {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            sqlite3_close(db)
        }
        XCTAssertEqual(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try UsageSQLite.read(path: path) { reader in
            let statement = try UsageSQLite.prepare("SELECT value FROM fixture", database: reader)
            defer { sqlite3_finalize(statement) }
            return try UsageSQLite.next(statement)
        }) { error in
            XCTAssertEqual(ScanFailure.classify(error), .databaseUnavailable)
        }
    }

    func testSQLiteSnapshotRejectsSourceChangedAfterReading() throws {
        let path = try database("CREATE TABLE fixture (value INTEGER)")
        let snapshot = try UsageSQLite.Snapshot.capture(path: path)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertThrowsError(try snapshot.verifyUnchanged(path: path)) {
            XCTAssertEqual(ScanFailure.classify($0), .sourceChanged)
        }
    }

    private func segment(at root: URL, session: String, request: String, input: Int = 10) throws -> URL {
        let directory = root.appendingPathComponent(session).appendingPathComponent("segments")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("segment.jsonl")
        let lines = [
            #"{"type":"session.config.loaded","data":{"project_root":"/fixture/project"}}"#,
            "{\"type\":\"model.response.completed\",\"request_id\":\"\(request)\",\"ts\":\"2026-09-22T10:00:00Z\",\"data\":{\"model\":\"fixture\",\"input_tokens\":\(input),\"output_tokens\":5}}"
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    func testQwenInterruptedScanReusesOnlyCompletedFilesInNewStore() async throws {
        let directory = try temporaryDirectory()
        let sources = directory.appendingPathComponent("sources")
        let checkpoints = directory.appendingPathComponent("checkpoints")
        _ = try segment(at: sources, session: "a", request: "first")
        _ = try segment(at: sources, session: "b", request: "second")
        final class Holder: @unchecked Sendable { weak var context: ScanContext? }
        let holder = Holder()
        let interrupted = ScanContext(providerID: "qwen-work", onUpdate: { progress in
            if progress.stage == .reading && progress.completedFiles == 1 { holder.context?.cancel() }
        })
        holder.context = interrupted
        do {
            _ = try await ScanContext.$current.withValue(interrupted) {
                try await QwenWorkEventStore(checkpointDirectory: checkpoints).events(under: sources)
            }
            XCTFail("The second file should have been stopped")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cancelled) }

        let resumed = ScanContext(providerID: "qwen-work")
        let events = try await ScanContext.$current.withValue(resumed) {
            try await QwenWorkEventStore(checkpointDirectory: checkpoints).events(under: sources)
        }
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.reduce(0) { $0 + $1.tokens.total }, 30)
        XCTAssertEqual(resumed.snapshot().cacheHits, 1, "Only the fully completed file may be reused")
        XCTAssertEqual(resumed.snapshot().completedFiles, 1, "The incomplete file must be read again")
    }

    func testQoderSegmentCheckpointReusesResultsAndDetectsChangedFile() async throws {
        let directory = try temporaryDirectory()
        let sources = directory.appendingPathComponent("sources")
        let checkpoints = directory.appendingPathComponent("checkpoints")
        _ = try segment(at: sources, session: "a", request: "first")
        _ = try segment(at: sources, session: "b", request: "second")
        let initial = try await QoderCliSegmentStore(checkpointDirectory: checkpoints).scan(under: sources)
        XCTAssertEqual(initial.events.count, 2)
        let context = ScanContext(providerID: "qoder-cli")
        let resumed = try await ScanContext.$current.withValue(context) {
            try await QoderCliSegmentStore(checkpointDirectory: checkpoints).scan(under: sources)
        }
        XCTAssertEqual(resumed.events, initial.events)
        XCTAssertEqual(resumed.projectRoots, initial.projectRoots)
        XCTAssertEqual(context.snapshot().cacheHits, 2)
        XCTAssertEqual(context.snapshot().completedFiles, 0)

        _ = try segment(at: sources, session: "a", request: "first", input: 100)
        let changedContext = ScanContext(providerID: "qoder-cli")
        let changed = try await ScanContext.$current.withValue(changedContext) {
            try await QoderCliSegmentStore(checkpointDirectory: checkpoints).scan(under: sources)
        }
        XCTAssertEqual(changed.events.reduce(0) { $0 + $1.tokens.total }, 120)
        XCTAssertEqual(changedContext.snapshot().cacheHits, 1)
    }

    func testDoubaoCorruptMirrorFailsWithoutReplacingTheOriginal() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("doubao.json")
        let original = Data("not-json".utf8)
        try original.write(to: file)
        let store = DoubaoWorkStore(fileURL: file, dataDirectory: directory)
        do {
            _ = try await DoubaoWorkProvider(store: store, ledger: FileMtimeCache()).fetchDailyRecords()
            XCTFail("Corrupt history must not be reported as a successful empty result")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheUnreadable) }
        await store.seedForTesting([])
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testDoubaoMissingMirrorIsAnEmptySourceNotAReadFailure() async throws {
        let directory = try temporaryDirectory()
        let store = DoubaoWorkStore(fileURL: directory.appendingPathComponent("missing.json"), dataDirectory: directory)
        let records = try await DoubaoWorkProvider(store: store, ledger: FileMtimeCache()).fetchDailyRecords()
        XCTAssertTrue(records.isEmpty)
    }

    func testDoubaoFutureMirrorVersionIsPreservedAndReported() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("doubao.json")
        await DoubaoWorkStore(fileURL: file, dataDirectory: directory).seedForTesting([])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["version"] = 999
        let original = try JSONSerialization.data(withJSONObject: object)
        try original.write(to: file)
        let store = DoubaoWorkStore(fileURL: file, dataDirectory: directory)
        do {
            _ = try await store.allItemsForScan()
            XCTFail("An unknown future version is not an empty history")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cacheIncompatible) }
        await store.seedForTesting([])
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testWorkBuddyCompletedFileCheckpointIsReusableAcrossScanners() async throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("fixture.jsonl")
        let checkpointDirectory = directory.appendingPathComponent("checkpoints")
        try Data(#"{"type":"message","role":"assistant","sessionId":"fixture","timestamp":1700000000000,"providerData":{"model":"fixture","rawUsage":{"prompt_tokens":10,"completion_tokens":5,"prompt_cache_hit_tokens":2,"credit":0.1}}}"#.utf8).write(to: file)
        let initial = try await WorkBuddyDetailScanner(checkpointDirectory: checkpointDirectory).allDetails(urls: [file])
        let context = ScanContext(providerID: "workbuddy")
        let resumed = try await ScanContext.$current.withValue(context) {
            try await WorkBuddyDetailScanner(checkpointDirectory: checkpointDirectory).allDetails(urls: [file])
        }
        XCTAssertEqual(resumed, initial)
        XCTAssertEqual(resumed.reduce(0) { $0 + $1.tokens.total }, 15)
        XCTAssertEqual(context.snapshot().cacheHits, 1)
        XCTAssertEqual(context.snapshot().completedFiles, 0)
    }
}
