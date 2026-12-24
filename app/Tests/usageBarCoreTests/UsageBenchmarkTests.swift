import CryptoKit
import Foundation
import XCTest
@testable import usageBarCore
import usageBarProviders

/// Opt-in, release-only source-reading benchmark. Never launches the app or account readers.
/// The pinned old build defines USAGEBAR_BASELINE_BENCHMARK; the current build always uses ScanContext.
final class UsageBenchmarkTests: XCTestCase {
    private static var usesScanContext: Bool {
        #if USAGEBAR_BASELINE_BENCHMARK
        return false
        #else
        return true
        #endif
    }
    private struct ReadResult: Sendable {
        let provider: String
        let seconds: Double
        let failed: Bool
    }

    private struct ProviderResult: Codable {
        let provider: String
        let seconds: Double
        let result: String
        let entryHash: String
        let dailyHash: String
        let detailHash: String
        let dailyDetailTokenTotalsAgree: Bool
    }

    private struct Report: Codable {
        let formatVersion = 1
        let phase: String
        let sample: Int
        let scope = "registered-local-providers-only-not-ui-or-network"
        let networkDisabled: Bool
        let scanContextEnabled: Bool
        let startedWithSavedLedger: Bool
        let readSeconds: Double
        let finalSaveSeconds: Double
        let providers: [ProviderResult]
    }

    private struct EntryContent: Codable {
        let key: String
        let records: [String]
        let details: [String]
        let credits: String?
    }

    func testRegisteredProvidersBenchmark() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["USAGEBAR_BENCHMARK"] == "1" else { throw XCTSkip("Explicit benchmark opt-in required.") }
        #if DEBUG
        XCTFail("Performance evidence must be produced by a release build.")
        return
        #else
        guard UsageRuntime.isIsolated, !UsageRuntime.allowsNetwork,
              env["USAGEBAR_SOURCE_HOME"] != nil,
              let keyHex = env["USAGEBAR_BENCHMARK_KEY"], keyHex.count == 64,
              let sample = Int(env["USAGEBAR_BENCHMARK_SAMPLE"] ?? ""), (1...3).contains(sample),
              let phase = env["USAGEBAR_BENCHMARK_PHASE"], ["cold", "warm"].contains(phase) else {
            XCTFail("Benchmark requires an isolated root, explicit source home, no network, and run metadata.")
            return
        }
        var keyBytes = Data()
        for offset in stride(from: 0, to: keyHex.count, by: 2) {
            let start = keyHex.index(keyHex.startIndex, offsetBy: offset)
            let end = keyHex.index(start, offsetBy: 2)
            guard let byte = UInt8(keyHex[start..<end], radix: 16) else {
                XCTFail("Benchmark digest key must be valid hexadecimal.")
                return
            }
            keyBytes.append(byte)
        }
        let digestKey = SymmetricKey(data: keyBytes)
        let startedWithSavedLedger = FileManager.default.fileExists(atPath: FileMtimeCache.diskPath.path)
        if phase == "cold", startedWithSavedLedger {
            XCTFail("Cold benchmark requires a fresh isolated ledger; existing data is never deleted.")
            return
        }
        _ = await FileMtimeCache.shared.loadFromDisk()
        UsageBarProviders.registerAll()
        let providers = ProviderRegistry.all
        #if USAGEBAR_BASELINE_BENCHMARK
        XCTAssertEqual(providers.count, 10, "The pinned baseline predates the new tools.")
        #else
        XCTAssertEqual(Set(providers.map(\.id)), ["claude-code", "cowork", "qoder-cli", "qoder-ide",
            "qwen-work", "doubao-work", "codex", "workbuddy", "opencode", "dsh", "antigravity", "pi"])
        #endif
        XCTAssertEqual(Set(providers.map(\.id)).count, providers.count)
        let start = ProcessInfo.processInfo.systemUptime
        var readings: [ReadResult] = []
        await withTaskGroup(of: ReadResult.self) { group in
            for provider in providers {
                group.addTask {
                    let began = ProcessInfo.processInfo.systemUptime
                    let failed: Bool
                    #if USAGEBAR_BASELINE_BENCHMARK
                    do { _ = try await provider.fetchDailyRecords(); failed = false }
                    catch { failed = true } // Do not put paths or error payloads in benchmark output.
                    #else
                    // Match the production provider invocation: task-local context, cancellation checks,
                    // true finished/error stages, and utility priority. UI aggregation remains out of scope.
                    let context = ScanContext(providerID: provider.id)
                    let task = Task.detached(priority: .utility) {
                        await ScanContext.$current.withValue(context) {
                            do {
                                try ScanContext.checkCancellation()
                                _ = try await provider.fetchDailyRecords()
                                try ScanContext.checkCancellation()
                                context.setStage(.finished)
                                return false
                            } catch {
                                let failure = ScanFailure.classify(error)
                                context.recordFailure(failure)
                                context.setStage(failure == .cancelled ? .stopped : .finished)
                                return true
                            }
                        }
                    }
                    failed = await task.value
                    #endif
                    return ReadResult(provider: provider.id,
                                      seconds: ProcessInfo.processInfo.systemUptime - began, failed: failed)
                }
            }
            for await reading in group {
                readings.append(reading)
                _ = await FileMtimeCache.shared.saveToDiskThrottled()
            }
        }
        let readSeconds = ProcessInfo.processInfo.systemUptime - start
        let saveStart = ProcessInfo.processInfo.systemUptime
        _ = await FileMtimeCache.shared.saveToDisk()
        let saveSeconds = ProcessInfo.processInfo.systemUptime - saveStart
        let entries = await FileMtimeCache.shared.allEntries()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        func canonical<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
                .replacingOccurrences(of: UsageRuntime.stateDirectory.path, with: "<state>")
                .replacingOccurrences(of: UsageRuntime.sourceHomeDirectory.path, with: "<source>")
        }
        func hash<T: Encodable>(_ value: T) throws -> String {
            let data = Data(try canonical(value).utf8)
            return HMAC<SHA256>.authenticationCode(for: data, using: digestKey)
                .map { String(format: "%02x", $0) }.joined()
        }
        var results: [ProviderResult] = []
        for reading in readings.sorted(by: { $0.provider < $1.provider }) {
            let id = reading.provider
            let relevant = entries.filter {
                $0.records.contains { $0.provider == id } || $0.details.contains { $0.provider == id }
                    || (id == "qoder-cli" && $0.qoderCredits != nil)
            }
            let daily = relevant.flatMap(\.records).filter { $0.provider == id }
            let details = relevant.flatMap(\.details).filter { $0.provider == id }
            var byDay: [String: [Int]] = [:]
            var listTokens: [String: Int] = [:]
            var detailTokens: [String: Int] = [:]
            for record in daily {
                byDay[record.date, default: [0, 0]][0] += record.token
                byDay[record.date, default: [0, 0]][1] += record.cachedToken
                listTokens[record.date, default: 0] += record.token
            }
            for detail in details { detailTokens[detail.date, default: 0] += detail.tokens.total }
            let contents = try relevant.map { entry in
                try canonical(EntryContent(key: entry.filePath,
                    records: try entry.records.filter { $0.provider == id }.map(canonical).sorted(),
                    details: try entry.details.filter { $0.provider == id }.map(canonical).sorted(),
                    credits: try entry.qoderCredits.map(canonical)))
            }.sorted()
            results.append(ProviderResult(provider: id, seconds: reading.seconds,
                result: reading.failed ? "failure" : (relevant.isEmpty ? "no-confirmed-entries" : "completed"),
                entryHash: try hash(contents), dailyHash: try hash(byDay),
                detailHash: try hash(try details.map(canonical).sorted()),
                dailyDetailTokenTotalsAgree: listTokens.filter { $0.value != 0 } == detailTokens.filter { $0.value != 0 }))
        }
        let report = Report(phase: phase, sample: sample, networkDisabled: !UsageRuntime.allowsNetwork,
            scanContextEnabled: Self.usesScanContext,
            startedWithSavedLedger: startedWithSavedLedger, readSeconds: readSeconds,
            finalSaveSeconds: saveSeconds, providers: results)
        // This is the only intended report output: no source paths, names, content, or exact consumption.
        print("USAGEBAR_BENCHMARK_JSON " + String(decoding: try encoder.encode(report), as: UTF8.self))
        #endif
    }
}
