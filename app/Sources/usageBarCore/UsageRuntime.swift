import Foundation

/// Keeps developer validation away from the user's production history and preferences.
public enum UsageRuntime {
    struct Configuration: Sendable {
        let testRoot: URL?
        let stateDirectory: URL
        let sourceHomeDirectory: URL
        let defaultsSuiteName: String?
        let allowsNetwork: Bool
    }

    enum ConfigurationError: Error {
        case missingTestRoot, invalidTestRoot, invalidSourceHome, invalidEmbeddedConfiguration
    }

    /// Validated before any path is returned: a malformed test launch never falls back to real data.
    private static let configuration: Configuration = {
        do {
            return try resolve(
                environment: ProcessInfo.processInfo.environment,
                isolatedBuild: Bundle.main.object(forInfoDictionaryKey: "UsageBarIsolatedBuild") as? Bool == true,
                embeddedTestRoot: Bundle.main.object(forInfoDictionaryKey: "UsageBarTestRoot") as? String,
                embeddedSourceHome: Bundle.main.object(forInfoDictionaryKey: "UsageBarSourceHome") as? String,
                embeddedAllowNetwork: Bundle.main.object(forInfoDictionaryKey: "UsageBarAllowNetwork") as? Bool == true,
                bundleIdentifier: Bundle.main.bundleIdentifier,
                isApplicationBundle: Bundle.main.bundlePath.hasSuffix(".app"),
                productionHome: FileManager.default.homeDirectoryForCurrentUser,
                productionState: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("usageBar", isDirectory: true))
        } catch {
            fatalError("Unsafe usageBar test configuration: provide a separate absolute test root and an independent test app identity.")
        }
    }()

    static func resolve(environment: [String: String], isolatedBuild: Bool,
                        embeddedTestRoot: String? = nil, embeddedSourceHome: String? = nil,
                        embeddedAllowNetwork: Bool = false,
                        bundleIdentifier: String? = nil, isApplicationBundle: Bool = false,
                        productionHome: URL, productionState: URL) throws -> Configuration {
        // Embedded paths are accepted only in an explicitly isolated, independently identified .app.
        // A production app with stray test keys must fail, never quietly use or ignore them.
        if isolatedBuild || embeddedTestRoot != nil || embeddedSourceHome != nil || embeddedAllowNetwork {
            guard isolatedBuild, isApplicationBundle,
                  let bundleIdentifier, !bundleIdentifier.isEmpty,
                  bundleIdentifier != "com.yuanchenyu.usageBar" else {
                throw ConfigurationError.invalidEmbeddedConfiguration
            }
        }
        let isolated = isolatedBuild || environment["USAGEBAR_TEST_ROOT"] != nil
        let testRoot = environment["USAGEBAR_TEST_ROOT"] ?? embeddedTestRoot
        let sourceHome = environment["USAGEBAR_SOURCE_HOME"] ?? embeddedSourceHome
        guard isolated else {
            guard sourceHome == nil else { throw ConfigurationError.missingTestRoot }
            return Configuration(testRoot: nil, stateDirectory: productionState,
                                 sourceHomeDirectory: productionHome, defaultsSuiteName: nil, allowsNetwork: true)
        }
        guard let raw = testRoot else { throw ConfigurationError.missingTestRoot }
        guard !raw.isEmpty, raw.hasPrefix("/") else { throw ConfigurationError.invalidTestRoot }
        let root = try canonicalURL(URL(fileURLWithPath: raw, isDirectory: true))
        let realHome = try canonicalURL(productionHome).path
        let realState = try canonicalURL(productionState).path
        guard root.path != "/", root.path != realHome,
              root.path != realState, !root.path.hasPrefix(realState + "/") else {
            throw ConfigurationError.invalidTestRoot
        }
        let state = try canonicalURL(root.appendingPathComponent("state", isDirectory: true))
        guard state.path.hasPrefix(root.path + "/"),
              state.path != realState, !state.path.hasPrefix(realState + "/") else {
            throw ConfigurationError.invalidTestRoot
        }
        let source: URL
        if sourceHome == "~" {
            // 发给别的电脑验收的测试包：打包时不知道对方的用户名，写 "~" = 运行这台机器的用户目录（只读）
            source = productionHome
        } else if let rawSource = sourceHome {
            guard !rawSource.isEmpty, rawSource.hasPrefix("/") else { throw ConfigurationError.invalidSourceHome }
            source = URL(fileURLWithPath: rawSource, isDirectory: true).standardizedFileURL
        } else {
            source = root.appendingPathComponent("sources", isDirectory: true)
        }
        // Stable FNV-1a hash: preferences stay separate for each explicitly selected test workspace.
        let hash = root.path.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return Configuration(testRoot: root, stateDirectory: state, sourceHomeDirectory: source,
                             defaultsSuiteName: "com.yuanchenyu.usageBar.test." + String(hash, radix: 16),
                             allowsNetwork: embeddedAllowNetwork || environment["USAGEBAR_ALLOW_NETWORK"] == "1")
    }

    public static var isIsolated: Bool { configuration.testRoot != nil }
    public static var stateDirectory: URL { configuration.stateDirectory }
    public static var sourceHomeDirectory: URL { configuration.sourceHomeDirectory }
    /// Configuration edits always remain in the test workspace, even when reading real source logs.
    public static var configurationHomeDirectory: URL {
        guard let root = configuration.testRoot else { return configuration.sourceHomeDirectory }
        guard let directory = try? canonicalURL(root.appendingPathComponent("configuration-home", isDirectory: true)),
              directory.path.hasPrefix(root.path + "/") else {
            fatalError("Isolated configuration directory must remain inside USAGEBAR_TEST_ROOT.")
        }
        return directory
    }

    // Foundation can spell an existing /private/tmp path as /tmp, but leaves a not-yet-created
    // child as /private/tmp. Resolve the closest existing ancestor with POSIX realpath so
    // safety checks and the preferences identity stay stable before/after first launch.
    private static func canonicalURL(_ input: URL) throws -> URL {
        var ancestor = input.standardizedFileURL
        var suffix: [String] = []
        var info = stat()
        while lstat(ancestor.path, &info) != 0 {
            guard errno == ENOENT, ancestor.path != "/" else { throw ConfigurationError.invalidTestRoot }
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
        }
        guard let resolved = realpath(ancestor.path, nil) else { throw ConfigurationError.invalidTestRoot }
        defer { free(resolved) }
        var result = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        for component in suffix { result.appendPathComponent(component, isDirectory: true) }
        return result
    }
    public static var allowsNetwork: Bool { configuration.allowsNetwork }
    public static var allowsSystemChanges: Bool { !isIsolated }
    public static var defaultsSuiteName: String? { configuration.defaultsSuiteName }
    public static var defaults: UserDefaults {
        guard let suite = defaultsSuiteName else { return .standard }
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("Unable to create isolated usageBar preferences.")
        }
        return defaults
    }
}
