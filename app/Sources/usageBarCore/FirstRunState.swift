import Foundation

/// Presentation state is kept separate from usage records and from guide dismissal.
public enum ProviderReadOutcome: String, Sendable, Codable {
    case detecting, reading, ready, noRecords, notFound, needsConfiguration
    case needsAuthorization, failed, stopping, stopped
}

public struct ProviderReadState: Sendable, Identifiable {
    public let id: String
    public var outcome: ProviderReadOutcome
    public var startedAt: Date
    public var progress: ScanProgress?
    public var failure: ScanFailure?
    public var hasHistory: Bool
    public var hasQuotaResult = false
    public var finishedAt: Date?

    public init(id: String, outcome: ProviderReadOutcome = .detecting,
                startedAt: Date = Date(), hasHistory: Bool = false) {
        self.id = id; self.outcome = outcome; self.startedAt = startedAt
        self.hasHistory = hasHistory
    }

    public var isRunning: Bool { [.detecting, .reading, .stopping].contains(outcome) }
    public var isSuccessful: Bool { outcome == .ready }
    public var needsAttention: Bool {
        [.failed, .needsConfiguration, .needsAuthorization, .stopped].contains(outcome)
            || !(progress?.warnings.isEmpty ?? true)
    }

    public var offersAuthorizationHelp: Bool {
        outcome == .needsAuthorization || failure == .notLoggedIn
            || (id == "doubao-work" && failure == .permissionDenied)
    }

    public func elapsed(at date: Date = Date()) -> TimeInterval {
        max(0, (finishedAt ?? date).timeIntervalSince(startedAt))
    }
}

/// Finishing a read and enabling future recording are independent facts.
/// This policy never inspects the current time window's amount: a quiet day does not
/// invalidate historical results and is not evidence that a tool needs restarting.
public enum ProviderReadCompletion {
    /// A scan marker or an empty credit container is not user history. Real zero-valued
    /// records still count: presence of an observation, not a positive amount, is the test.
    public static func hasLocalHistory(providerID: String, entries: [FileCacheEntry]) -> Bool {
        entries.contains { entry in
            entry.records.contains { $0.provider == providerID }
                || entry.details.contains { $0.provider == providerID }
                || (providerID == "qoder-cli" && !(entry.qoderCredits?.observations.isEmpty ?? true))
        }
    }

    public static func recordingEnabled(for providerID: String,
                                        qoder: () -> Bool, qwenWork: () -> Bool) -> Bool? {
        switch providerID {
        case "qoder-cli": return qoder()
        case "qwen-work": return qwenWork()
        default: return nil
        }
    }

    public static func outcome(providerID: String, hasTrustedRecords: Bool,
                               failure: ScanFailure?, isPresent: Bool,
                               recordingEnabled: Bool?) -> ProviderReadOutcome {
        if failure == .cancelled { return .stopped }
        if failure != nil { return .failed }
        // Historical usage remains visible, but must not hide the missing recording setup.
        if isPresent, recordingEnabled == false { return .needsConfiguration }
        if hasTrustedRecords { return .ready }
        if isPresent, providerID == "doubao-work" { return .needsAuthorization }
        return isPresent ? .noRecords : .notFound
    }
}

/// Explicit allowlist: no raw errors, file names, titles, paths, or exact usage amounts.
public enum ScanDiagnosticReport {
    public static func render(version: String, systemVersion: String, architecture: String,
                              optimizedBuild: Bool, states: [ProviderReadState],
                              mergedRefreshes: Int, persistenceFailure: ScanFailure?) -> String {
        var lines = ["usageBar 本地读取诊断", "版本: \(version)", "系统: \(systemVersion)",
                     "处理器: \(architecture)", "构建: \(optimizedBuild ? "正式性能模式" : "开发模式")",
                     "合并的重复刷新: \(mergedRefreshes)",
                     "历史保存: \(persistenceFailure?.rawValue ?? "正常")", ""]
        for state in states {
            let p = state.progress
            lines.append("工具: \(state.id) | 结果: \(state.outcome.rawValue) | 阶段: \(p?.stage.rawValue ?? "detecting")")
            lines.append(String(format: "耗时: %.2f 秒 | 已完成文件: %d | 命中: %d | 发现文件: %d | 读取字节: %d",
                                state.elapsed(), p?.completedFiles ?? 0, p?.cacheHits ?? 0,
                                p?.totalFiles ?? 0, p?.bytesRead ?? 0))
            lines.append("错误类别: \(state.failure?.rawValue ?? "none") | 损坏行: \(p?.malformedLines ?? 0) | 保留历史: \(state.hasHistory ? "是" : "否")")
            let warnings = p?.warnings.map(\.rawValue) ?? []
            lines.append("警告类别: \(warnings.isEmpty ? "none" : warnings.joined(separator: ","))")
        }
        lines += ["", "报告仅在本地生成；复制或打开反馈页不会自动提交。",
                  "不包含账号、路径、对话、凭据或个人精确消耗。"]
        return lines.joined(separator: "\n")
    }
}

extension ScanDiagnosticReport {
    /// 「反馈问题」预填进 GitHub issue 正文的那段（v0.3.49）。比 `render` 紧凑：整段要放进网址，
    /// 每个工具一行、字段用 ASCII 分隔。白名单同 `render`：只有类别、阶段、耗时、文件数，没有路径、账号、对话和用量。
    public static func renderIssueBody(version: String, systemVersion: String, architecture: String,
                                       optimizedBuild: Bool, states: [ProviderReadState],
                                       persistenceFailure: ScanFailure?, focus: String?) -> String {
        var lines = ["**遇到了什么**：（在这里写一句）", "", "---",
                     "usageBar \(version) · macOS \(systemVersion) · \(architecture)\(optimizedBuild ? "" : " · dev")",
                     "history: \(persistenceFailure?.rawValue ?? "ok")"]
        if let focus, states.contains(where: { $0.id == focus }) { lines.append("focus: \(focus)") }
        for state in states {
            let p = state.progress
            let warnings = p?.warnings.map(\.rawValue).joined(separator: ",") ?? ""
            lines.append(String(format: "%@: %@ | %@ | %.1fs | files %d/%d | err %@ | warn %@",
                                state.id, state.outcome.rawValue, p?.stage.rawValue ?? "detecting", state.elapsed(),
                                p?.completedFiles ?? 0, p?.cacheHits ?? 0, state.failure?.rawValue ?? "none",
                                warnings.isEmpty ? "none" : warnings))
        }
        lines += ["", "（自动填入：只有版本、系统、各工具状态、耗时、文件数和错误类别；不含路径、账号、对话和精确用量）"]
        return lines.joined(separator: "\n")
    }
}

/// 打开 GitHub 新建 issue 页（正文预填）。只拼网址、不发请求：用户在网页上点 Create 才提交。
public enum FeedbackLink {
    public static let newIssue = "https://github.com/ChanningYuan/usageBar/issues/new"
    /// 网址超过这个长度时退回空白 issue 页（GitHub 对过长的网址会直接报错）
    public static let maximumURLLength = 8000

    public static func newIssueURL(body: String) -> URL? {
        var components = URLComponents(string: newIssue)
        components?.queryItems = [URLQueryItem(name: "body", value: body)]
        if let url = components?.url, url.absoluteString.utf8.count <= maximumURLLength { return url }
        return URL(string: newIssue)
    }
}
