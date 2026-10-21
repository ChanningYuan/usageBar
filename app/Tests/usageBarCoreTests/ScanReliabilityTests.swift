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

    /// 中间一行坏了：跳过这一行、记一条提醒，其余行照常入账（0.3.49）。整份不入账的话，
    /// 这个文件之后的用量永远进不来。
    func testMalformedLineIsSkippedWithAWarningAndTheRestCommits() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\nnot-json\n{\"n\":2}\n".write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var rows = 0
        try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url) { _ in rows += 1 }
        }
        XCTAssertEqual(rows, 2)
        XCTAssertEqual(context.snapshot().malformedLines, 1)
        XCTAssertEqual(context.snapshot().warnings, [.malformedData])
        XCTAssertNil(context.snapshot().failure)
        XCTAssertEqual(context.snapshot().completedFiles, 1)
        XCTAssertTrue(context.canCommitCurrentRead)
    }

    /// 末尾没写完的半行（文件不以换行结尾）：工具正在写，静默跳过，不算坏行
    func testUnterminatedLastLineIsNotReportedAsMalformed() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\n{\"n\":2,\"partial".write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var rows = 0
        try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url) { _ in rows += 1 }
        }
        XCTAssertEqual(rows, 1)
        XCTAssertEqual(context.snapshot().malformedLines, 0)
        XCTAssertTrue(context.snapshot().warnings.isEmpty)
        XCTAssertTrue(context.canCommitCurrentRead)
    }

    func testStandaloneParserKeepsValidRowsWhenNoProductionScanContextIsPresent() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\nnot-json\n{\"n\":2}\n".write(to: url, atomically: true, encoding: .utf8)
        var rows = 0
        try JSONLReader.forEachLine(at: url) { _ in rows += 1 }
        XCTAssertEqual(rows, 2)
    }

    /// 预筛挡掉的行不解析（0.3.48 的提速）：不含关键字的行坏没坏都不看，只有含关键字的坏行才记提醒
    func testPrefilterParsesOnlyMatchingLines() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"kind\":\"usage\",\"n\":1}\ntruncated-json\n{\"kind\":\"usage\" broken\n"
            .write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        var rows = 0
        try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url, lineNeedle: "usage") { _ in rows += 1 }
        }
        XCTAssertEqual(rows, 1)
        XCTAssertEqual(context.snapshot().malformedLines, 1, "Only the matching broken line is diagnosed")
        XCTAssertTrue(context.canCommitCurrentRead)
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

    /// 有坏行的文件照常入账（坏行跳过、记提醒）；真读不了的文件不入账、账本里上次的数原样保留，
    /// 也不影响同一来源里其他文件（0.3.49）
    func testBadLineStillCommitsButUnreadableFileKeepsItsHistory() async throws {
        let root = try temporaryDirectory()
        let damaged = root.appendingPathComponent("damaged.jsonl")
        let unreadable = root.appendingPathComponent("unreadable.jsonl")
        let checkpointDirectory = root.appendingPathComponent("checkpoints")
        let ledgerURL = root.appendingPathComponent("ledger.json")
        try "{\"n\":1}\nnot-json\n{\"n\":2}\n".write(to: damaged, atomically: true, encoding: .utf8)
        try "{\"n\":3}\n".write(to: unreadable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
        }
        let cache = FileMtimeCache(persistenceURL: ledgerURL)
        let original = entry(unreadable.path, value: 42)
        await cache.store(original)
        let checkpoints = ScanCheckpointStore(directory: checkpointDirectory)
        let damagedSnapshot = try ScanFileSnapshot.capture(at: damaged)
        let context = ScanContext(providerID: "test")
        try await ScanContext.$current.withValue(context) {
            var rows = 0
            try JSONLReader.forEachLine(at: damaged) { _ in rows += 1 }
            XCTAssertEqual(rows, 2)
            let stored = await cache.store(entry(damaged.path, value: rows))
            XCTAssertTrue(stored)
            try checkpoints.save([rows], kind: "test", source: damaged, snapshot: damagedSnapshot, version: 1)
            do {
                try JSONLReader.forEachLine(at: unreadable) { _ in }
                XCTFail("An unreadable file must report its failure")
            } catch {
                XCTAssertEqual(ScanFailure.classify(error), .permissionDenied)
                try ScanContext.skipUnreadableFile(error)
            }
            let saved = await cache.saveToDisk()
            XCTAssertEqual(saved, .saved(2))
        }
        XCTAssertNil(context.snapshot().failure)
        XCTAssertEqual(Set(context.snapshot().warnings), [.malformedData, .permissionDenied])
        let restored = FileMtimeCache(persistenceURL: ledgerURL)
        await restored.loadFromDisk()
        let preserved = await restored.entry(forPath: unreadable.path)
        let completed = await restored.entry(forPath: damaged.path)
        XCTAssertEqual(preserved, original)
        XCTAssertEqual(completed?.records.first?.token, 2)
        XCTAssertEqual(try checkpoints.load(kind: "test", source: damaged, snapshot: damagedSnapshot,
            version: 1, as: [Int].self), [2])
    }

    /// 「无响应」按没有进展算：读一行、换阶段、长查询的心跳都算还在动
    func testProgressAndTouchResetTheStallClock() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\n".write(to: url, atomically: true, encoding: .utf8)
        let context = ScanContext(providerID: "test")
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertGreaterThanOrEqual(context.secondsSinceProgress, 0.05)
        try ScanContext.$current.withValue(context) { try JSONLReader.forEachLine(at: url) { _ in } }
        XCTAssertLessThan(context.secondsSinceProgress, 0.05)
        Thread.sleep(forTimeInterval: 0.05)
        context.touch()
        XCTAssertLessThan(context.secondsSinceProgress, 0.05)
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

    /// 读的过程中文件被写了（正在用的对话）：不算失败。调用方按读之前的修改时间和大小入账，
    /// 下一轮状态对不上自然重读补上（0.3.49；之前每轮都判失败，正在用的对话数字一直不动）
    func testFileWrittenDuringReadIsNotAFailureAndIsReadAgainNextRound() throws {
        let url = try temporaryDirectory().appendingPathComponent("sample.jsonl")
        try "{\"n\":1}\n".write(to: url, atomically: true, encoding: .utf8)
        let before = try ScanFileSnapshot.capture(at: url)
        let context = ScanContext(providerID: "test")
        var rows = 0
        try ScanContext.$current.withValue(context) {
            try JSONLReader.forEachLine(at: url) { _ in
                rows += 1
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("{\"n\":2}\n".utf8))
            }
        }
        XCTAssertEqual(rows, 1, "The appended row belongs to the next round")
        XCTAssertNil(context.snapshot().failure)
        XCTAssertTrue(context.canCommitCurrentRead)
        XCTAssertNotEqual(try ScanFileSnapshot.capture(at: url), before, "Next round sees a changed file")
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
