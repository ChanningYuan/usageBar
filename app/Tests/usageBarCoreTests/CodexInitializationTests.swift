import XCTest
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

    /// 停止读取：已经存进账本的对话留着（主列表和明细同一条，两边一致），没读完的不入账
    func testStoppedScanKeepsCompletedFileResult() async throws {
        let home = try root()
        try write(home, id: "first", hour: "01", amount: 10)
        try write(home, id: "second", hour: "02", amount: 20)
        let ledger = FileMtimeCache()
        let hook = StopAtSecondFile()
        let context = ScanContext(providerID: "codex", onUpdate: { hook.observe($0) })
        hook.context = context
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        do {
            _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
            XCTFail("Expected the second source read to stop")
        } catch { XCTAssertEqual(ScanFailure.classify(error), .cancelled) }
        let value1 = await total(ledger)
        XCTAssertEqual(value1, 10, "Stopping must retain previously committed usable results")
        let value2 = await ledger.details(forProvider: "codex").reduce(0) { $0 + $1.tokens.total }
        XCTAssertEqual(value2, 10)
        XCTAssertEqual(context.snapshot().committedUnits, 1)

        // 下一轮从账本接着读，补上没读完的那个
        let rows = try await ScanContext.$current.withValue(ScanContext(providerID: "codex")) {
            try await provider.fetchDailyRecords()
        }
        XCTAssertEqual(rows.reduce(0) { $0 + $1.token }, 30)
        let value3 = await ledger.details(forProvider: "codex").reduce(0) { $0 + $1.tokens.total }
        XCTAssertEqual(value3, 30)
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

    /// 这个文件这次读不了（没有读权限）：只影响它自己，别的对话照常更新，本次读取记一条提醒而不是整体失败
    private func makeUnreadable(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
    }

    func testUnreadableFileDoesNotPreventOtherSessionsFromBeingSaved() async throws {
        let home = try root()
        try makeUnreadable(try write(home, id: "bad", hour: "01", amount: 999))
        try write(home, id: "good", hour: "02", amount: 20)
        let ledger = FileMtimeCache()
        let context = ScanContext(providerID: "codex")
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        let rows = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
        XCTAssertEqual(rows.reduce(0) { $0 + $1.token }, 20)
        let value4 = await total(ledger)
        XCTAssertEqual(value4, 20)
        let details = await ledger.details(forProvider: "codex")
        XCTAssertEqual(Set(details.map(\.sessionId)), ["good"])
        XCTAssertTrue(context.snapshot().warnings.contains(.permissionDenied))
        XCTAssertNil(context.snapshot().failure, "One unreadable file is a warning, not a failed read")
        XCTAssertEqual(context.snapshot().committedUnits, 1)
    }

    /// 原对话这轮读不了（连文件头都读不了，只能靠文件名认出它）：它的分叉不能按全量算，
    /// 否则原对话复制进分叉的那段会被当成新用量
    func testUnreadableParentCannotMakeItsChildReplayCountAsNewUsage() async throws {
        let home = try root()
        try makeUnreadable(try write(home, id: "parent", hour: "01", amount: 100))
        try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 30)
        let ledger = FileMtimeCache()
        let context = ScanContext(providerID: "codex")
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
        let value5 = await total(ledger)
        XCTAssertEqual(value5, 30)
        let details = await ledger.details(forProvider: "codex")
        XCTAssertEqual(details.reduce(0) { $0 + $1.tokens.total }, 30)
        XCTAssertFalse(details.contains { $0.sessionId == "child" })
        XCTAssertTrue(context.snapshot().warnings.contains(.permissionDenied))
    }

    /// 原对话这轮读不了：它和它的分叉都保留上次的数，别的对话照常更新
    func testUnreadableParentKeepsItsForksAtPreviousNumbersWhileOthersUpdate() async throws {
        let home = try root()
        try write(home, id: "parent", hour: "01", amount: 100)
        try write(home, id: "child", hour: "02", amount: 150, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 10)
        let ledger = FileMtimeCache()
        let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
        _ = try await provider.fetchDailyRecords()
        let value6 = await total(ledger)
        XCTAssertEqual(value6, 160, "parent 100 + child 150 over its parent's 100 + independent 10")
        let before = await ledger.details(forProvider: "codex").filter { $0.sessionId != "independent" }

        try makeUnreadable(try write(home, id: "parent", hour: "01", amount: 120))
        try write(home, id: "child", hour: "02", amount: 190, parent: "parent")
        try write(home, id: "independent", hour: "03", amount: 30)
        let context = ScanContext(providerID: "codex")
        _ = try await ScanContext.$current.withValue(context) { try await provider.fetchDailyRecords() }
        let value7 = await total(ledger)
        XCTAssertEqual(value7, 180)
        let after = await ledger.details(forProvider: "codex")
        XCTAssertEqual(after.reduce(0) { $0 + $1.tokens.total }, 180)
        XCTAssertEqual(after.filter { $0.sessionId != "independent" }.sorted { $0.sessionId < $1.sessionId },
                       before.sorted { $0.sessionId < $1.sessionId })
        XCTAssertTrue(context.snapshot().warnings.contains(.permissionDenied))
    }

    /// 显式开启、release 构建、读真实日志但账本写在独立测试目录：首次读取与第二次读取各量一遍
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
            let ledger = FileMtimeCache(persistenceURL: state.appendingPathComponent("ledger.json"), automaticallySaves: true)
            let provider = CodexProvider(codexHome: home, cache: ledger, detailScanner: CodexDetailScanner())
            var seconds: [Double] = []
            for _ in 0..<2 {
                let start = ProcessInfo.processInfo.systemUptime
                _ = try await ScanContext.$current.withValue(ScanContext(providerID: "codex")) {
                    try await provider.fetchDailyRecords()
                }
                seconds.append(ProcessInfo.processInfo.systemUptime - start)
            }
            let saveStart = ProcessInfo.processInfo.systemUptime
            _ = await ledger.saveToDisk()
            print(String(format: "[codex-profile] run=%d cold=%.6f warm=%.6f final_save=%.6f files=%d",
                         run, seconds[0], seconds[1], ProcessInfo.processInfo.systemUptime - saveStart, files.count))
        }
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
