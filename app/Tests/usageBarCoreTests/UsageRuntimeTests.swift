import Foundation
import XCTest
@testable import usageBarCore
@testable import usageBarProviders

final class UsageRuntimeTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/runtime-example", isDirectory: true)
    private var productionState: URL { home.appendingPathComponent("Library/Application Support/usageBar") }

    private func resolve(_ environment: [String: String], isolatedBuild: Bool = false) throws -> UsageRuntime.Configuration {
        try UsageRuntime.resolve(environment: environment, isolatedBuild: isolatedBuild,
                                 productionHome: home, productionState: productionState)
    }

    private func embedded(root: String?, source: String? = nil, environment: [String: String] = [:],
                          isolatedBuild: Bool = true, identifier: String? = "com.yuanchenyu.usageBar.testing",
                          isApp: Bool = true, allowNetwork: Bool = false) throws -> UsageRuntime.Configuration {
        try UsageRuntime.resolve(environment: environment, isolatedBuild: isolatedBuild,
                                 embeddedTestRoot: root, embeddedSourceHome: source,
                                 embeddedAllowNetwork: allowNetwork,
                                 bundleIdentifier: identifier, isApplicationBundle: isApp,
                                 productionHome: home, productionState: productionState)
    }

    func testProductionDefaultsAreUnchanged() throws {
        let config = try resolve([:])
        XCTAssertNil(config.testRoot)
        XCTAssertEqual(config.stateDirectory, productionState)
        XCTAssertEqual(config.sourceHomeDirectory, home)
        XCTAssertNil(config.defaultsSuiteName)
        XCTAssertTrue(config.allowsNetwork)
    }

    func testIsolatedBuildCannotFallBackWithoutExplicitRoot() {
        XCTAssertThrowsError(try resolve([:], isolatedBuild: true))
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": ""]))
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": "relative/test"]))
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": "/"]))
    }

    func testIndependentAppCanUseEmbeddedPathsWithoutEnvironment() throws {
        let root = "/private/tmp/usagebar-runtime-embedded"
        let config = try embedded(root: root, source: home.path)
        XCTAssertEqual(config.testRoot?.path, root)
        XCTAssertEqual(config.stateDirectory.path, root + "/state")
        XCTAssertEqual(config.sourceHomeDirectory, home)
        XCTAssertNotNil(config.defaultsSuiteName)
        XCTAssertFalse(config.allowsNetwork)
    }

    func testEmbeddedSourceDefaultsToSyntheticHome() throws {
        let config = try embedded(root: "/private/tmp/usagebar-runtime-embedded")
        XCTAssertEqual(config.sourceHomeDirectory.path, "/private/tmp/usagebar-runtime-embedded/sources")
    }

    /// 发给别的电脑验收的包：不知道对方用户名，用 "~" 指运行者的用户目录；联网也只能写进包里
    func testPortableTestAppReadsTheRunningUsersHomeAndMayUseNetwork() throws {
        let root = "/private/tmp/usagebar-runtime-embedded"
        let config = try embedded(root: root, source: "~", allowNetwork: true)
        XCTAssertEqual(config.sourceHomeDirectory, home)
        XCTAssertEqual(config.stateDirectory.path, root + "/state")
        XCTAssertTrue(config.allowsNetwork)
        XCTAssertThrowsError(try embedded(root: nil, isolatedBuild: false, allowNetwork: true))
        XCTAssertThrowsError(try embedded(root: root, source: "~/x"))
    }

    func testEmbeddedPathsRequireAnIndependentIsolatedApp() {
        let root = "/private/tmp/usagebar-runtime-embedded"
        XCTAssertThrowsError(try embedded(root: root, isolatedBuild: false))
        XCTAssertThrowsError(try embedded(root: root, identifier: "com.yuanchenyu.usageBar"))
        XCTAssertThrowsError(try embedded(root: root, identifier: nil))
        XCTAssertThrowsError(try embedded(root: root, isApp: false))
        XCTAssertThrowsError(try embedded(root: nil))
    }

    func testEmbeddedPathsUseTheSameSafetyValidationAsEnvironment() {
        XCTAssertThrowsError(try embedded(root: "relative"))
        XCTAssertThrowsError(try embedded(root: ""))
        XCTAssertThrowsError(try embedded(root: home.path))
        XCTAssertThrowsError(try embedded(root: productionState.path))
        XCTAssertThrowsError(try embedded(root: "/private/tmp/usagebar-runtime-embedded", source: "relative"))
    }

    func testExplicitEnvironmentOverridesEmbeddedPathsWithoutInvalidFallback() throws {
        let config = try embedded(root: "/private/tmp/usagebar-runtime-embedded", source: home.path,
            environment: ["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-override",
                          "USAGEBAR_SOURCE_HOME": "/private/tmp/usagebar-runtime-source-override"])
        XCTAssertEqual(config.stateDirectory.path, "/private/tmp/usagebar-runtime-override/state")
        XCTAssertEqual(config.sourceHomeDirectory.path, "/private/tmp/usagebar-runtime-source-override")
        XCTAssertThrowsError(try embedded(root: "/private/tmp/usagebar-runtime-embedded",
                                          environment: ["USAGEBAR_TEST_ROOT": ""]))
    }

    func testProductionDirectoriesCannotBeUsedAsTestRoot() {
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": home.path]))
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": productionState.path]))
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": productionState.appendingPathComponent("test").path]))
    }

    func testReadOnlyRealSourceOverrideDoesNotChangeOutputDirectory() throws {
        let config = try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-a",
                                  "USAGEBAR_SOURCE_HOME": home.path])
        XCTAssertEqual(config.stateDirectory.path, "/private/tmp/usagebar-runtime-unit-a/state")
        XCTAssertEqual(config.sourceHomeDirectory, home)
        XCTAssertFalse(config.allowsNetwork)
        XCTAssertNotNil(config.defaultsSuiteName)
    }

    func testSourceOverrideRequiresIsolatedAbsoluteRoot() {
        XCTAssertThrowsError(try resolve(["USAGEBAR_SOURCE_HOME": home.path]))
        XCTAssertThrowsError(try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-a",
                                         "USAGEBAR_SOURCE_HOME": "relative"]))
    }

    func testNetworkIsExplicitlyOptedInForIsolatedRuns() throws {
        XCTAssertFalse(try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-a"]).allowsNetwork)
        XCTAssertTrue(try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-a",
                                  "USAGEBAR_ALLOW_NETWORK": "1"]).allowsNetwork)
    }

    func testPreferencesAreStableWithinOneRootAndSeparatedAcrossRoots() throws {
        let a = try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-a"])
        let sameA = try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-a"])
        let b = try resolve(["USAGEBAR_TEST_ROOT": "/private/tmp/usagebar-runtime-unit-b"])
        XCTAssertEqual(a.defaultsSuiteName, sameA.defaultsSuiteName)
        XCTAssertNotEqual(a.defaultsSuiteName, b.defaultsSuiteName)
        XCTAssertNotEqual(a.defaultsSuiteName, "com.yuanchenyu.usageBar")
    }

    func testNewAndExistingTemporaryDirectoryKeepSameIdentityAndOutputPaths() throws {
        let root = URL(fileURLWithPath: "/private/tmp/usagebar-runtime-created-\(UUID().uuidString)", isDirectory: true)
        let before = try resolve(["USAGEBAR_TEST_ROOT": root.path])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("configuration-home"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let after = try resolve(["USAGEBAR_TEST_ROOT": root.path])
        let alias = try resolve(["USAGEBAR_TEST_ROOT": root.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")])
        XCTAssertEqual(before.testRoot, after.testRoot)
        XCTAssertEqual(before.stateDirectory, after.stateDirectory)
        XCTAssertEqual(before.defaultsSuiteName, after.defaultsSuiteName)
        XCTAssertEqual(before.defaultsSuiteName, alias.defaultsSuiteName)
    }

    func testSymlinkCannotRedirectStateIntoProduction() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("usagebar-runtime-symlink-\(UUID().uuidString)")
        let root = workspace.appendingPathComponent("test")
        let production = workspace.appendingPathComponent("production")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: production, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("state"), withDestinationURL: production)
        XCTAssertThrowsError(try UsageRuntime.resolve(environment: ["USAGEBAR_TEST_ROOT": root.path],
            isolatedBuild: false, productionHome: home, productionState: production))
    }

    @MainActor
    func testLiveIsolatedStoresCannotResolveToProduction() throws {
        guard ProcessInfo.processInfo.environment["USAGEBAR_TEST_ROOT"] != nil else {
            throw XCTSkip("Run with an explicit USAGEBAR_TEST_ROOT to verify live store isolation.")
        }
        XCTAssertTrue(UsageRuntime.isIsolated)
        XCTAssertFalse(UsageRuntime.allowsSystemChanges)
        let prefix = UsageRuntime.stateDirectory.path + "/"
        let paths = [FileMtimeCache.diskPath, RateLimitStore.diskPath, QuotaHistoryStore.defaultPath,
                     QwenWorkBillingStore.defaultPath, DoubaoWorkStore.defaultPath]
        for path in paths { XCTAssertTrue(path.path.hasPrefix(prefix), path.lastPathComponent) }
        XCTAssertTrue(QoderUsageEnvGate.profilePath.path.hasPrefix(UsageRuntime.configurationHomeDirectory.path + "/"))
        XCTAssertNil(QwenWorkWebTokenKeychain.load())
        XCTAssertFalse(QwenWorkWebTokenKeychain.save(QwenWorkWebTokenRecord(token: "synthetic-value", source: .manual)))
        QwenWorkWebTokenKeychain.delete() // Must be a no-op, not a deletion of the user's cache.
    }

    func testGateEditsOnlyIsolatedProfileAndPreservesUnrelatedConfiguration() throws {
        guard ProcessInfo.processInfo.environment["USAGEBAR_TEST_ROOT"] != nil else {
            throw XCTSkip("An explicit isolated workspace is required for configuration-write verification.")
        }
        let profile = QoderUsageEnvGate.profilePath
        guard !FileManager.default.fileExists(atPath: profile.path) else {
            throw XCTSkip("Use a fresh isolated workspace; this test never overwrites an existing profile.")
        }
        try FileManager.default.createDirectory(at: profile.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profile) }
        let untouched = "# synthetic unrelated configuration\nexport KEEP_ME=1\n"
        try untouched.write(to: profile, atomically: true, encoding: .utf8)
        XCTAssertTrue(QoderUsageEnvGate.enable(QoderUsageEnvGate.qoderEnvName))
        let enabled = try String(contentsOf: profile, encoding: .utf8)
        XCTAssertTrue(enabled.contains("export KEEP_ME=1"))
        XCTAssertTrue(enabled.contains("export QODER_EXPOSE_TOKEN_USAGE=1"))
        XCTAssertFalse(enabled.contains("export QODERCN_EXPOSE_TOKEN_USAGE=1"))
        XCTAssertTrue(QoderUsageEnvGate.disable(QoderUsageEnvGate.qoderEnvName))
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), untouched)
    }
}
