import XCTest
@testable import usageBarCore

/// All inputs and destinations are synthetic and private to each test.
final class ScanReliabilityTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usagebar-scan-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func entry(_ key: String, value: Int = 1) -> FileCacheEntry {
        FileCacheEntry(filePath: key, mtime: Date(timeIntervalSince1970: 1), size: value,
                       records: [FileDailyRecord(provider: "test", date: "2026-10-03", token: value)])
    }

    func testMalformedLineIsDiagnosedButProductionFileCannotCommitPartialRows() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\nnot-json\n{\"n\":2}\n".write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var rows = 0
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url) { _ in rows += 1 }
        }) { error in XCTAssertEqual(ScanFailure.classify(error), .malformedData) }
        XCTAssertEqual(rows, 2)
        XCTAssertEqual(context.snapshot().malformedLines, 1)
        XCTAssertEqual(context.snapshot().warnings, [.malformedData])
        XCTAssertEqual(context.snapshot().failure, .malformedData)
        XCTAssertEqual(context.snapshot().completedFiles, 0)
        XCTAssertFalse(context.canCommitCurrentRead)
    }

    func testStandaloneParserKeepsValidRowsWhenNoProductionScanContextIsPresent() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\nnot-json\n{\"n\":2}\n".write(to: url, atomically: true, encoding: .utf8)
        var rows = 0
        try JSONLReader.forEachLine(at: url) { _ in rows += 1 }
        XCTAssertEqual(rows, 2)
    }

    func testProductionPrefilterCannotHideMalformedUnmatchedLine() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"kind\":\"usage\",\"n\":1}\ntruncated-json\n".write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var rows = 0
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url, lineNeedle: "usage") { _ in rows += 1 }
        }) { error in XCTAssertEqual(ScanFailure.classify(error), .malformedData) }
        XCTAssertEqual(rows, 1)
        XCTAssertFalse(context.canCommitCurrentRead)
    }

    func testProductionPrefilterStillCallsOnlyMatchingValidRows() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"kind\":\"message\",\"n\":1}\n{\"kind\":\"usage\",\"n\":2}\n"
            .write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var selected: [Int] = []
        try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url, lineNeedle: "usage") { row in
                selected.append(row["n"] as! Int)
            }
        }
        XCTAssertEqual(selected, [2])
        XCTAssertTrue(context.canCommitCurrentRead)
        XCTAssertEqual(context.snapshot().completedFiles, 1)
    }

    func testMalformedFileCannotReplaceHistoryOrSaveCheckpointButCompletedFileSurvives() async throws {
        let root = try temporaryDirectory()
        let goodSource = root.appendingPathComponent("complete.jsonl")
        let badSource = root.appendingPathComponent("incomplete.jsonl")
        let checkpointDirectory = root.appendingPathComponent("checkpoints")
        let ledgerURL = root.appendingPathComponent("ledger.json")
        try "{\"n\":1}\n".write(to: goodSource, atomically: true, encoding: .utf8)
        try "{\"n\":2}\ntruncated-json\n".write(to: badSource, atomically: true, encoding: .utf8)
        let cache = FileMtimeCache(persistenceURL: ledgerURL)
        let original = entry(badSource.path, value: 42)
        await cache.store(original)
        let checkpoints = ScanCheckpointStore(directory: checkpointDirectory)
        let goodSnapshot = try ScanFileSnapshot.capture(at: goodSource)
        let badSnapshot = try ScanFileSnapshot.capture(at: badSource)
        let context = ScanContext(providerID: "test")
        try await ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: goodSource) { _ in }
            let stored = await cache.store(entry(goodSource.path, value: 1))
            XCTAssertTrue(stored)
            try checkpoints.save([1], kind: "test", source: goodSource, snapshot: goodSnapshot, version: 1)
            do {
                try JSONLReader.forEachLine(at: badSource) { _ in }
                XCTFail("Incomplete production input must report its failure before returning")
            } catch {
                XCTAssertEqual(ScanFailure.classify(error), .malformedData)
            }
            let replaced = await cache.store(entry(badSource.path, value: 2))
            XCTAssertFalse(replaced)
            XCTAssertThrowsError(try checkpoints.save([2], kind: "test", source: badSource,
                snapshot: badSnapshot, version: 1))
            let saved = await cache.saveToDisk()
            XCTAssertEqual(saved, .saved(2))
        }
        let restored = FileMtimeCache(persistenceURL: ledgerURL)
        await restored.loadFromDisk()
        let preserved = await restored.entry(forPath: badSource.path)
        let completed = await restored.entry(forPath: goodSource.path)
        XCTAssertEqual(preserved, original)
        XCTAssertEqual(completed?.records.first?.token, 1)
        XCTAssertEqual(try checkpoints.load(kind: "test", source: goodSource, snapshot: goodSnapshot,
            version: 1, as: [Int].self), [1])
        XCTAssertNil(try checkpoints.load(kind: "test", source: badSource, snapshot: badSnapshot,
            version: 1, as: [Int].self))
    }

    func testCancellationStopsTheActualLineLoop() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try String(repeating: "{\"n\":1}\n", count: 1_000).write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var rows = 0
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url) { _ in rows += 1; context.cancel() }
        })
        XCTAssertEqual(rows, 1)
        XCTAssertEqual(context.snapshot().failure, .cancelled)
        XCTAssertFalse(context.canCommitCurrentRead)
        XCTAssertEqual(context.snapshot().completedFiles, 0)
    }

    func testRawLineTraversalPreservesPreviousSplitByteSemantics() throws {
        let url = try temporaryDirectory().appendingPathComponent("raw.jsonl")
        let data = Data("\n \t{\"n\":1}\r\n\n{\"n\":2} ".utf8)
        try data.write(to: url)
        var lines: [Data] = []
        try JSONLReader.forEachRawLine(at: url) { lines.append($0) }
        XCTAssertEqual(lines, data.split(separator: 0x0A).map { Data($0) })
    }

    func testRawLineCancellationDoesNotTraverseRemainingLargeTail() throws {
        let url = try temporaryDirectory().appendingPathComponent("raw.jsonl")
        let data = Data(("first\n" + String(repeating: "x", count: 1_048_576)).utf8)
        try data.write(to: url)
        let context = ScanContext(providerID: "qoder-cli")
        var rows = 0
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachRawLine(at: url) { _ in
                rows += 1
                context.cancel()
            }
        }) { error in XCTAssertEqual(ScanFailure.classify(error), .cancelled) }
        XCTAssertEqual(rows, 1)
        XCTAssertLessThan(context.snapshot().bytesRead, data.count)
        XCTAssertEqual(context.snapshot().completedFiles, 0)
    }

    func testChangedFileCannotBeMarkedComplete() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\n".write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url) { _ in
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("{\"n\":2}\n".utf8))
            }
        }) { error in XCTAssertEqual(ScanFailure.classify(error), .sourceChanged) }
        XCTAssertFalse(context.canCommitCurrentRead)
    }

    func testMissingOptionalDirectoryAndCancelledEnumerationAreDifferent() throws {
        let root = try temporaryDirectory()
        let context = ScanContext(providerID: "test")
        let files = try ScanContext.$current.withValue(context) {
            try JSONLReader.findFiles(under: root.appendingPathComponent("not-installed")) { _ in true }
        }
        XCTAssertTrue(files.isEmpty)
        XCTAssertNil(context.snapshot().failure)
        context.cancel()
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try JSONLReader.findFiles(under: root) { _ in true }
        })
    }

    func testSwallowedReadFailureStillCannotOverwriteConfirmedEntry() async throws {
        let root = try temporaryDirectory()
        let cache = FileMtimeCache()
        let original = entry("source", value: 42)
        await cache.store(original)
        let context = ScanContext(providerID: "test")
        let committed = await ScanContext.$current.withValue(context) {
            try? JSONLReader.forEachLine(at: root.appendingPathComponent("missing.jsonl")) { _ in }
            return await cache.store(entry("source", value: 0))
        }
        let retained = await cache.entry(forPath: "source")
        XCTAssertFalse(committed)
        XCTAssertEqual(retained, original)
    }

    func testCancelledScanCanFlushPreviouslyConfirmedWorkButCannotCommitNewWork() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let cache = FileMtimeCache(persistenceURL: url)
        await cache.store(entry("complete"))
        let context = ScanContext(providerID: "test")
        context.cancel()
        let result = await ScanContext.$current.withValue(context) {
            let committed = await cache.storeBatch([entry("partial")], removing: ["complete"])
            let saved = await cache.saveToDisk()
            return (committed, saved)
        }
        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1, .saved(1))
        let restored = FileMtimeCache(persistenceURL: url)
        let load = await restored.loadFromDisk()
        let keys = await restored.allEntries().map(\.filePath)
        XCTAssertEqual(load, .loaded(1))
        XCTAssertEqual(keys, ["complete"])
    }

    /// 0.3.48 及以前写的账本只存到秒：升级后必须照常命中，不然每个文件都要重读一遍
    /// （2026-10-16 本机实测 58/58 个仍在的源文件全部失效、215.8 MB 要重读）
    func testLegacyWholeSecondEntryStillHitsAfterUpgrade() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        try """
        {"schemaVersion":\(PersistedCache.currentSchemaVersion),"savedAt":"2026-10-15T00:00:00Z","entries":[
         {"filePath":"/src/a.jsonl","mtime":"2026-10-15T08:30:12Z","size":100,"records":[],"details":[]}]}
        """.write(to: url, atomically: true, encoding: .utf8)
        let cache = FileMtimeCache(persistenceURL: url)
        let load = await cache.loadFromDisk()
        XCTAssertEqual(load, .loaded(1))
        let actual = try XCTUnwrap(ISODateParser.parse("2026-10-15T08:30:12.734Z"))
        let hit = await cache.lookup(filePath: "/src/a.jsonl", mtime: actual, size: 100)
        let later = await cache.lookup(filePath: "/src/a.jsonl", mtime: actual.addingTimeInterval(1), size: 100)
        let grown = await cache.lookup(filePath: "/src/a.jsonl", mtime: actual, size: 101)
        XCTAssertNotNil(hit, "The file has not changed since the old version recorded it")
        XCTAssertNil(later)
        XCTAssertNil(grown)
    }

    /// 新写的条目带精确修改时间：同一秒内又写了同样长度的内容，也要重读
    func testPreciseEntryRequiresTheExactModificationTime() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let actual = try XCTUnwrap(ISODateParser.parse("2026-10-15T08:30:12.734Z"))
        let cache = FileMtimeCache(persistenceURL: url)
        await cache.store(FileCacheEntry(filePath: "/src/b.jsonl", mtime: actual, size: 10, records: []))
        _ = await cache.saveToDisk()
        let restored = FileMtimeCache(persistenceURL: url)
        await restored.loadFromDisk()
        let hit = await restored.lookup(filePath: "/src/b.jsonl", mtime: actual, size: 10)
        let sameSecond = await restored.lookup(filePath: "/src/b.jsonl", mtime: actual.addingTimeInterval(0.1), size: 10)
        XCTAssertNotNil(hit, "Precision survives the ISO 8601 round trip")
        XCTAssertNil(sameSecond)
    }

    func testIncompatibleLedgerBytesAreNeverOverwritten() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let original = Data("{\"schemaVersion\":999,\"futurePrivateData\":true}".utf8)
        try original.write(to: url)
        let cache = FileMtimeCache(persistenceURL: url)
        let load = await cache.loadFromDisk()
        await cache.store(entry("new"))
        let save = await cache.saveToDisk()
        XCTAssertEqual(load, .blocked(.cacheIncompatible))
        XCTAssertEqual(save, .blocked(.cacheIncompatible))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testCorruptLedgerBytesAreNeverOverwritten() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let original = Data("incomplete-json".utf8)
        try original.write(to: url)
        let cache = FileMtimeCache(persistenceURL: url)
        let load = await cache.loadFromDisk()
        await cache.store(entry("new"))
        let save = await cache.saveToDisk()
        XCTAssertEqual(load, .blocked(.cacheUnreadable))
        XCTAssertEqual(save, .blocked(.cacheUnreadable))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testSaveFailureIsReportedAndCanBeRetriedWithoutLosingMemory() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let cache = FileMtimeCache(persistenceURL: url)
        await cache.loadFromDisk()
        await cache.store(entry("complete"))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let failed = await cache.saveToDisk()
        XCTAssertEqual(failed, .failed(.saveFailed))
        try FileManager.default.removeItem(at: url)
        let saved = await cache.saveToDisk()
        XCTAssertEqual(saved, .saved(1))
    }

    func testStandaloneCacheHasNoImplicitDiskDestination() async {
        let cache = FileMtimeCache()
        await cache.store(entry("memory-only"))
        let result = await cache.saveToDisk()
        XCTAssertEqual(result, .memoryOnly)
    }

    func testCompletedEntryTriggersAutomaticSaveWithoutAnotherProviderFinishing() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let cache = FileMtimeCache(persistenceURL: url, automaticallySaves: true)
        await cache.store(entry("only-provider"))
        for _ in 0..<50 {
            if FileManager.default.fileExists(atPath: url.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let restored = FileMtimeCache(persistenceURL: url)
        let load = await restored.loadFromDisk()
        XCTAssertEqual(load, .loaded(1))
    }

    func testSameSecondSameSizeModificationIsNotACacheHit() async {
        let cache = FileMtimeCache()
        let date = Date(timeIntervalSince1970: 1_800_000_000.125)
        await cache.store(FileCacheEntry(filePath: "sample", mtime: date, size: 10, records: []))
        let changed = await cache.lookup(filePath: "sample", mtime: date.addingTimeInterval(0.25), size: 10)
        XCTAssertNil(changed)
    }

    func testPreciseModificationTimeSurvivesLedgerSaveAndReload() async throws {
        let url = try temporaryDirectory().appendingPathComponent("ledger.json")
        let date = Date(timeIntervalSince1970: 1_800_000_000.123456)
        let cache = FileMtimeCache(persistenceURL: url)
        await cache.store(FileCacheEntry(filePath: "sample", mtime: date, size: 10, records: []))
        await cache.saveToDisk()
        let restored = FileMtimeCache(persistenceURL: url)
        await restored.loadFromDisk()
        let hit = await restored.lookup(filePath: "sample", mtime: date, size: 10)
        XCTAssertNotNil(hit)
    }

    func testCheckpointVersionAndSourceIdentityAreValidated() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.jsonl")
        try "{\"n\":1}\n".write(to: source, atomically: true, encoding: .utf8)
        let snapshot = try ScanFileSnapshot.capture(at: source)
        let store = ScanCheckpointStore(directory: root.appendingPathComponent("checkpoints"))
        try store.save([1, 2], kind: "test", source: source, snapshot: snapshot, version: 1)
        let restored = ScanCheckpointStore(directory: root.appendingPathComponent("checkpoints"))
        XCTAssertEqual(try restored.load(kind: "test", source: source, snapshot: snapshot, version: 1,
                                         as: [Int].self), [1, 2])
        XCTAssertNil(try restored.load(kind: "test", source: source, snapshot: snapshot, version: 2,
                                       as: [Int].self))
        try "{\"n\":123}\n".write(to: source, atomically: true, encoding: .utf8)
        XCTAssertNil(try restored.load(kind: "test", source: source,
                                       snapshot: ScanFileSnapshot.capture(at: source), version: 1, as: [Int].self))
    }

    func testCorruptCheckpointIsOnlyAWarningAndDoesNotBlockFreshReads() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.jsonl")
        let directory = root.appendingPathComponent("checkpoints")
        try "{\"n\":1}\n".write(to: source, atomically: true, encoding: .utf8)
        let snapshot = try ScanFileSnapshot.capture(at: source)
        let store = ScanCheckpointStore(directory: directory)
        try store.save([1], kind: "test", source: source, snapshot: snapshot, version: 1)
        let checkpoint = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory,
                                                       includingPropertiesForKeys: nil).first)
        try Data("corrupt".utf8).write(to: checkpoint)
        let context = ScanContext(providerID: "test")
        let loaded = try ScanContext.$current.withValue(context) {
            try store.load(kind: "test", source: source, snapshot: snapshot, version: 1, as: [Int].self)
        }
        XCTAssertNil(loaded)
        XCTAssertEqual(context.snapshot().warnings, [.cacheUnreadable])
        XCTAssertNil(context.snapshot().failure)
        XCTAssertTrue(context.canCommitCurrentRead)
    }

    func testDiscardedIndependentFailureDoesNotPoisonOtherUnitsButRemainsVisible() {
        let context = ScanContext(providerID: "codex")
        context.recordFailure(.sourceChanged)
        XCTAssertFalse(context.canCommitCurrentRead)
        context.discardFailedUnit(asWarning: .sourceChanged)
        XCTAssertTrue(context.canCommitCurrentRead)
        XCTAssertNil(context.snapshot().failure)
        XCTAssertTrue(context.snapshot().warnings.contains(.sourceChanged))
        context.committedUnit()
        XCTAssertEqual(context.snapshot().committedUnits, 1)
    }

    func testDiscardingFailedUnitCanNeverClearCancellation() {
        let context = ScanContext(providerID: "codex")
        context.cancel()
        context.discardFailedUnit(asWarning: .sourceChanged)
        XCTAssertTrue(context.isCancellationRequested)
        XCTAssertFalse(context.canCommitCurrentRead)
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try ScanContext.checkCancellation()
        })
    }
}
