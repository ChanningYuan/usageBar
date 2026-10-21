import Foundation
import XCTest
import usageBarCore
@testable import usageBarProviders

final class QwenWorkRefreshCancellationTests: XCTestCase {
    private actor Trace {
        var steps: [String] = []
        func append(_ value: String) { steps.append(value) }
    }

    func testDesktopCancellationNeverReachesCatalogOrBrowserAuthorization() async {
        await assertCancelledPipeline(at: "desktop", expected: ["desktop"])
    }

    func testCatalogCancellationNeverReachesBrowserAuthorization() async {
        await assertCancelledPipeline(at: "catalog", expected: ["desktop", "catalog"])
    }

    func testLateWebResponseCannotBePublishedAfterCancellation() async {
        await assertCancelledPipeline(at: "web", expected: ["desktop", "catalog", "web"])
    }

    func testActiveRefreshRetainsTheOriginalOrderAndResult() async throws {
        let trace = Trace()
        let context = ScanContext(providerID: "qwen-work")
        let result = try await ScanContext.$current.withValue(context) {
            try await QwenWorkBillingStore.runRefreshLines(
                desktop: { await trace.append("desktop"); return true },
                catalog: { await trace.append("catalog") },
                web: { await trace.append("web"); return .off })
        }
        let steps = await trace.steps
        XCTAssertEqual(steps, ["desktop", "catalog", "web"])
        XCTAssertTrue(result.0)
        XCTAssertEqual(result.1, .off)
    }

    func testCancelledPublicRefreshDoesNotLoadCredentialsOrCreateCache() async {
        let path = unusedCachePath()
        let store = QwenWorkBillingStore(fileURL: path)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.refresh(force: true, preciseMode: true)
        }
        let refreshed = await task.value
        XCTAssertFalse(refreshed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path))
    }

    func testCancelledWebLineThrowsBeforeAnyCredentialAccess() async {
        let path = unusedCachePath()
        let store = QwenWorkBillingStore(fileURL: path)
        let context = ScanContext(providerID: "qwen-work")
        context.cancel()
        do {
            _ = try await ScanContext.$current.withValue(context) {
                try await store.refreshWebLine(now: Date(), preciseMode: true)
            }
            XCTFail("Cancelled web reads must stop before keychain or Chrome access")
        } catch {
            XCTAssertEqual(ScanFailure.classify(error), .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path))
    }

    private func assertCancelledPipeline(at stage: String, expected: [String]) async {
        let trace = Trace()
        let context = ScanContext(providerID: "qwen-work")
        do {
            _ = try await ScanContext.$current.withValue(context) {
                try await QwenWorkBillingStore.runRefreshLines(
                    desktop: {
                        await trace.append("desktop")
                        if stage == "desktop" { context.cancel() }
                        return true
                    },
                    catalog: {
                        await trace.append("catalog")
                        if stage == "catalog" { context.cancel() }
                    },
                    web: {
                        await trace.append("web")
                        if stage == "web" { context.cancel() }
                        return .valid(expiresAt: Date(timeIntervalSince1970: 0), source: .chrome)
                    })
            }
            XCTFail("The cancelled pipeline must not return a publishable result")
        } catch {
            XCTAssertEqual(ScanFailure.classify(error), .cancelled)
        }
        let steps = await trace.steps
        XCTAssertEqual(steps, expected)
    }

    private func unusedCachePath() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("usagebar-qwen-cancel-\(UUID().uuidString)")
            .appendingPathComponent("billings.json")
    }
}
