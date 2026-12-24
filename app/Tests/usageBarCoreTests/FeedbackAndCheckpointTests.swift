import Foundation
import XCTest
@testable import usageBarCore

/// v0.3.49：「反馈问题」预填的 issue 正文、解析结果清理。
final class FeedbackAndCheckpointTests: XCTestCase {
    private func states() -> [ProviderReadState] {
        ["claude-code", "cowork", "qoder-cli", "qoder-ide", "qwen-work", "doubao-work", "codex", "workbuddy", "opencode",
         "dsh", "antigravity", "pi"]
            .map { id in
                var state = ProviderReadState(id: id, outcome: .failed, startedAt: Date(timeIntervalSinceNow: -12))
                state.failure = .readFailed
                return state
            }
    }

    func testIssueBodyFitsInURLAndKeepsFocus() throws {
        let body = ScanDiagnosticReport.renderIssueBody(version: "0.3.49", systemVersion: "Version 15.2 (Build 24C101)",
            architecture: "Apple silicon", optimizedBuild: true, states: states(),
            persistenceFailure: .saveFailed, focus: "workbuddy")
        XCTAssertTrue(body.contains("focus: workbuddy"))
        XCTAssertTrue(body.contains("history: saveFailed"))
        let url = try XCTUnwrap(FeedbackLink.newIssueURL(body: body))
        XCTAssertTrue(url.absoluteString.hasPrefix(FeedbackLink.newIssue + "?body="), "twelve tools must still fit")
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, FeedbackLink.maximumURLLength)
    }

    func testUnknownFocusIsNotWrittenIntoTheBody() {
        let body = ScanDiagnosticReport.renderIssueBody(version: "0.3.49", systemVersion: "x", architecture: "Intel",
            optimizedBuild: true, states: states(), persistenceFailure: nil, focus: "/Users/private/file")
        XCTAssertFalse(body.contains("private"))
    }

    func testOversizedBodyFallsBackToBlankIssuePage() {
        let url = FeedbackLink.newIssueURL(body: String(repeating: "中", count: 4000))
        XCTAssertEqual(url?.absoluteString, FeedbackLink.newIssue)
    }

    func testPruneRemovesOnlyIdleCheckpoints() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let idle = directory.appendingPathComponent("idle.json")
        let recent = directory.appendingPathComponent("recent.json")
        let other = directory.appendingPathComponent("note.txt")
        for file in [idle, recent, other] { try Data("{}".utf8).write(to: file) }
        let old = now.addingTimeInterval(-ScanCheckpointStore.maximumIdle - 3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: idle.path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: other.path)
        XCTAssertEqual(ScanCheckpointStore(directory: directory).prune(now: now), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: idle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only checkpoint files are touched")
    }
}
