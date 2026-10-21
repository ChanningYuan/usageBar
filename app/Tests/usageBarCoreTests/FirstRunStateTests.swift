import Foundation
import XCTest
@testable import usageBarCore

/// Pure state/diagnostic tests: no shared stores, preferences, source logs, or network.
final class FirstRunStateTests: XCTestCase {
    func testEmptyQoderScanMarkerIsNotHistoricalUsageAfterRestart() {
        let marker = FileCacheEntry(filePath: "usagebar://qoder-credits/synthetic/scan", mtime: Date(),
                                    size: 0, records: [], qoderCredits: QoderCreditFile(sourcePath: "synthetic"))
        XCTAssertFalse(ProviderReadCompletion.hasLocalHistory(providerID: "qoder-cli", entries: [marker]))
        XCTAssertFalse(ProviderReadCompletion.hasLocalHistory(providerID: "claude-code", entries: [marker]))
    }

    func testZeroValuedCreditObservationIsStillHistoricalUsage() {
        var credits = QoderCreditFile(sourcePath: "synthetic")
        credits.observations = [QoderCreditObservation(recordKey: "r", requestKey: "r", identityKind: "request",
            timestamp: Date(), sessionId: "s", model: "m", credits: 0, originalCredits: 0,
            billable: false, subagentId: nil, isSidechain: nil, attributionConflict: false, invalidFields: [])]
        let entry = FileCacheEntry(filePath: "synthetic", mtime: Date(), size: 1, records: [], qoderCredits: credits)
        XCTAssertTrue(ProviderReadCompletion.hasLocalHistory(providerID: "qoder-cli", entries: [entry]))
        XCTAssertFalse(ProviderReadCompletion.hasLocalHistory(providerID: "claude-code", entries: [entry]))
    }

    func testGuideDismissalAndFirstResultHaveIndependentKeys() {
        XCTAssertNotEqual(FirstRunMilestones.guideDismissedKey, FirstRunMilestones.firstResultKey)
        var preferences: [String: Bool] = [:]
        preferences[FirstRunMilestones.guideDismissedKey] = true
        XCTAssertTrue(preferences[FirstRunMilestones.guideDismissedKey] ?? false)
        XCTAssertFalse(preferences[FirstRunMilestones.firstResultKey] ?? false)
    }

    func testFirstSuccessRequiresCompletedTrustedRead() {
        for completed in [false, true] {
            for hasRecords in [false, true] {
                XCTAssertEqual(
                    FirstRunMilestones.isSuccessfulRead(completed: completed,
                        hasTrustedRecords: hasRecords, failure: nil),
                    completed && hasRecords)
            }
        }
    }

    func testEveryFailurePreventsFirstSuccessEvenWhenHistoryExists() {
        for failure in ScanFailure.allCases {
            XCTAssertFalse(FirstRunMilestones.isSuccessfulRead(completed: true,
                hasTrustedRecords: true, failure: failure), failure.rawValue)
        }
    }

    func testTrustedZeroDoesNotNeedPositiveTokenAmount() {
        // Trust is about a completed observation, not a token > 0 condition.
        XCTAssertTrue(FirstRunMilestones.isSuccessfulRead(completed: true,
            hasTrustedRecords: true, failure: nil))
        XCTAssertFalse(FirstRunMilestones.isSuccessfulRead(completed: true,
            hasTrustedRecords: false, failure: nil))
    }

    func testDisabledRecordingRemainsActionableEvenWithTrustedHistory() {
        for provider in ["qoder-cli", "qwen-work"] {
            let outcome = ProviderReadCompletion.outcome(providerID: provider, hasTrustedRecords: true,
                failure: nil, isPresent: true, recordingEnabled: false)
            let state = ProviderReadState(id: provider, outcome: outcome, hasHistory: true)
            XCTAssertEqual(state.outcome, .needsConfiguration)
            XCTAssertTrue(state.hasHistory)
            XCTAssertTrue(state.needsAttention)
        }
    }

    func testQoderAndQwenReadOnlyTheirOwnRecordingSwitch() {
        let qoder = ProviderReadCompletion.recordingEnabled(for: "qoder-cli", qoder: { true },
            qwenWork: { XCTFail("Qwen being disabled must not decide Qoder's status"); return false })
        XCTAssertEqual(qoder, true)
        XCTAssertEqual(ProviderReadCompletion.outcome(providerID: "qoder-cli", hasTrustedRecords: false,
            failure: nil, isPresent: true, recordingEnabled: qoder), .noRecords)
        let qwen = ProviderReadCompletion.recordingEnabled(for: "qwen-work",
            qoder: { XCTFail("Qoder's switch must not decide Qwen's status"); return true }, qwenWork: { false })
        XCTAssertEqual(qwen, false)
        XCTAssertEqual(ProviderReadCompletion.outcome(providerID: "qwen-work", hasTrustedRecords: false,
            failure: nil, isPresent: true, recordingEnabled: qwen), .needsConfiguration)
    }

    func testOtherProvidersDoNotReadUnrelatedRecordingSwitches() {
        XCTAssertNil(ProviderReadCompletion.recordingEnabled(for: "codex",
            qoder: { XCTFail("Unrelated setting read"); return false },
            qwenWork: { XCTFail("Unrelated setting read"); return false }))
    }

    func testEnabledRecordingWithHistoryIsReadyEvenOnAQuietDay() {
        // The policy deliberately has no current-window token/activity parameter.
        // Zero today and historical usage can both be true without requiring a restart.
        for provider in ["qoder-cli", "qwen-work"] {
            XCTAssertEqual(ProviderReadCompletion.outcome(providerID: provider, hasTrustedRecords: true,
                failure: nil, isPresent: true, recordingEnabled: true), .ready)
        }
    }

    func testReadFailuresAndStopAreNotHiddenByRecordingSetup() {
        for failure in ScanFailure.allCases {
            XCTAssertEqual(ProviderReadCompletion.outcome(providerID: "qoder-cli", hasTrustedRecords: true,
                failure: failure, isPresent: true, recordingEnabled: false),
                failure == .cancelled ? .stopped : .failed)
        }
    }

    func testMissingToolDoesNotAskForConfigurationAndHistoricalResultsRemainUsable() {
        XCTAssertEqual(ProviderReadCompletion.outcome(providerID: "qoder-cli", hasTrustedRecords: false,
            failure: nil, isPresent: false, recordingEnabled: false), .notFound)
        XCTAssertEqual(ProviderReadCompletion.outcome(providerID: "qoder-cli", hasTrustedRecords: true,
            failure: nil, isPresent: false, recordingEnabled: false), .ready)
    }

    func testAuthorizedZeroRemainsReadyButUnconfirmedRemoteAbsenceNeedsAuthorization() {
        for provider in ["cursor", "doubao-work"] {
            XCTAssertEqual(ProviderReadCompletion.outcome(providerID: provider, hasTrustedRecords: true,
                failure: nil, isPresent: true, recordingEnabled: nil), .ready)
            XCTAssertEqual(ProviderReadCompletion.outcome(providerID: provider, hasTrustedRecords: false,
                failure: nil, isPresent: true, recordingEnabled: nil), .needsAuthorization)
        }
    }

    func testLoginFailureOffersManualHelpWithoutBeingTreatedAsSuccessfulRead() {
        var loggedOut = ProviderReadState(id: "cursor", outcome: .failed, hasHistory: true)
        loggedOut.failure = .notLoggedIn
        XCTAssertTrue(loggedOut.offersAuthorizationHelp)
        XCTAssertFalse(loggedOut.isSuccessful)
        var denied = ProviderReadState(id: "doubao-work", outcome: .failed)
        denied.failure = .permissionDenied
        XCTAssertTrue(denied.offersAuthorizationHelp)
        var localPermission = ProviderReadState(id: "codex", outcome: .failed)
        localPermission.failure = .permissionDenied
        XCTAssertFalse(localPermission.offersAuthorizationHelp)
    }

    func testNoRecordsAndFailureRemainDifferentStates() {
        let empty = ProviderReadState(id: "codex", outcome: .noRecords)
        var failed = ProviderReadState(id: "codex", outcome: .failed, hasHistory: true)
        failed.failure = .permissionDenied
        XCTAssertFalse(empty.isSuccessful)
        XCTAssertFalse(failed.isSuccessful)
        XCTAssertFalse(empty.needsAttention)
        XCTAssertTrue(failed.needsAttention)
        XCTAssertNil(empty.failure)
        XCTAssertEqual(failed.failure, .permissionDenied)
        XCTAssertTrue(failed.hasHistory)
    }

    func testStopWaitsForReaderAcknowledgement() {
        let stopping = ProviderReadState(id: "codex", outcome: .stopping)
        let stopped = ProviderReadState(id: "codex", outcome: .stopped)
        XCTAssertTrue(stopping.isRunning)
        XCTAssertFalse(stopped.isRunning)
        XCTAssertFalse(stopped.isSuccessful)
        XCTAssertTrue(stopped.needsAttention)
    }

    func testTerminalStatesDoNotKeepRunning() {
        let terminal: [ProviderReadOutcome] = [.ready, .noRecords, .notFound,
            .needsConfiguration, .needsAuthorization, .failed, .stopped]
        for outcome in terminal {
            XCTAssertFalse(ProviderReadState(id: "codex", outcome: outcome).isRunning,
                           outcome.rawValue)
        }
    }

    func testWarningCannotDisappearBehindReadyState() {
        var state = ProviderReadState(id: "codex", outcome: .ready, hasHistory: true)
        XCTAssertFalse(state.needsAttention)
        let context = ScanContext(providerID: "codex")
        context.malformedLine()
        state.progress = context.snapshot()
        XCTAssertTrue(state.needsAttention)
        XCTAssertEqual(state.progress?.warnings, [.malformedData])
        XCTAssertEqual(state.progress?.malformedLines, 1)
        XCTAssertNil(state.failure)
    }

    func testElapsedTimeFreezesWhenReadFinishes() {
        let start = Date(timeIntervalSince1970: 1_000)
        var state = ProviderReadState(id: "codex", startedAt: start)
        XCTAssertEqual(state.elapsed(at: start.addingTimeInterval(12)), 12)
        state.finishedAt = start.addingTimeInterval(5)
        XCTAssertEqual(state.elapsed(at: start.addingTimeInterval(120)), 5)
        state.finishedAt = start.addingTimeInterval(-1)
        XCTAssertEqual(state.elapsed(at: start), 0)
    }

    func testDiagnosticContainsSafeErrorCategoryButNotRawErrorPayload() {
        let marker = "synthetic-private-account-title-token"
        let path = "/Users/synthetic-private-user/private-session.jsonl"
        let underlying = NSError(domain: "synthetic", code: 123,
            userInfo: [NSLocalizedDescriptionKey: marker, NSFilePathErrorKey: path])
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
            userInfo: [NSLocalizedDescriptionKey: marker, NSFilePathErrorKey: path,
                       NSUnderlyingErrorKey: underlying])
        var state = ProviderReadState(id: "codex", outcome: .failed, hasHistory: true)
        state.failure = ScanFailure.classify(error)
        let report = render([state])
        XCTAssertTrue(report.contains("permissionDenied"))
        XCTAssertTrue(report.contains("保留历史: 是"))
        XCTAssertFalse(report.contains(marker))
        XCTAssertFalse(report.contains(path))
        XCTAssertFalse(report.contains("private-session"))
        XCTAssertFalse(report.contains("NSCocoaErrorDomain"))
        XCTAssertFalse(report.contains("NSUnderlyingError"))
    }

    func testDiagnosticIncludesAllWarningCategories() {
        // A user who sees a warning must be able to distinguish incomplete input,
        // a reparsed checkpoint, and unsaved progress in the diagnostic preview.
        let context = ScanContext(providerID: "codex")
        context.recordWarning(.cacheUnreadable)
        context.recordWarning(.saveFailed)
        context.malformedLine()
        var state = ProviderReadState(id: "codex", outcome: .ready)
        state.progress = context.snapshot()
        let report = render([state])
        for warning in [ScanFailure.cacheUnreadable, .saveFailed, .malformedData] {
            XCTAssertTrue(report.contains(warning.rawValue), warning.rawValue)
        }
    }

    func testDiagnosticReportsHistorySaveFailureWithoutErasingSourceResult() {
        let state = ProviderReadState(id: "codex", outcome: .ready, hasHistory: true)
        let report = render([state], persistenceFailure: .saveFailed)
        XCTAssertTrue(report.contains("历史保存: saveFailed"))
        XCTAssertTrue(report.contains("结果: ready"))
        XCTAssertTrue(report.contains("保留历史: 是"))
    }

    private func render(_ states: [ProviderReadState], persistenceFailure: ScanFailure? = nil) -> String {
        ScanDiagnosticReport.render(version: "test", systemVersion: "test-system",
            architecture: "test-architecture", optimizedBuild: true, states: states,
            mergedRefreshes: 2, persistenceFailure: persistenceFailure)
    }
}
