import Foundation

/// Authorization changes invalidate results, even if an old network request ignores cancellation.
/// Access on the same actor as the coordinator. This does not change quota calculations.
public struct QuotaReadGenerations: Sendable {
    public struct Token: Sendable, Equatable { fileprivate let value: UUID }
    private var values: [String: Token] = [:]
    public init() {}

    public mutating func capture(_ logicalID: String) -> Token {
        if let token = values[logicalID] { return token }
        let token = Token(value: UUID())
        values[logicalID] = token
        return token
    }

    public mutating func invalidate(_ logicalID: String) {
        values[logicalID] = Token(value: UUID())
    }

    public func mayCommit(_ logicalID: String, token: Token, enabled: Bool, cancelled: Bool) -> Bool {
        enabled && !cancelled && values[logicalID] == token
    }
}

public enum QuotaReadEvidence {
    /// Presence of an actual numeric quota observation, not merely a successful transport.
    /// Zero is valid; empty arrays, plan names, text-only headlines and failed/stale results are not.
    public static func isTrusted(_ snapshot: RateLimitSnapshot) -> Bool {
        guard snapshot.error == nil else { return false }
        if snapshot.windows.contains(where: isTrustedWindow) { return true }
        if let credits = snapshot.credits {
            if credits.unlimited { return true }
            if let text = credits.balance, let balance = Double(text), balance.isFinite, balance >= 0 { return true }
        }
        if let cap = snapshot.spendCap,
           let limit = Double(cap.limit), let used = Double(cap.used),
           limit.isFinite, used.isFinite, limit >= 0, used >= 0 { return true }
        return false
    }

    public static func isTrustedWindow(_ window: RateLimitWindow) -> Bool {
        !window.kind.isEmpty && window.usedPercent.isFinite && window.usedPercent >= 0
            && (window.used.map { $0.isFinite && $0 >= 0 } ?? true)
            && (window.total.map { $0.isFinite && $0 >= 0 } ?? true)
    }

    /// A local UI summary of real observed fields. Missing or failed responses produce no rows.
    /// Keep this separate from diagnostics, which never include individual amounts.
    public static func summaryLines(_ snapshot: RateLimitSnapshot) -> [String] {
        guard isTrusted(snapshot) else { return [] }
        var lines = snapshot.windows.filter(isTrustedWindow).map { window in
            let label = window.label.isEmpty ? window.kind : window.label
            if let value = window.valueText, !value.isEmpty {
                let unit = ["qwen-work", "doubao-work"].contains(snapshot.providerId) ? " 积分" : ""
                return "\(label)：\(value)\(unit)"
            }
            let percent = window.usedPercent > 0 && window.usedPercent < 1
                ? "<1%" : "\(number(window.usedPercent.rounded()))%"
            var value = "已用 \(percent)"
            if let used = window.used, let total = window.total {
                value += "（\(number(used))/\(number(total)) 积分）"
            }
            return "\(label)：\(value)"
        }
        if let credits = snapshot.credits {
            if credits.unlimited { lines.append("按量积分：不限量") }
            else if let text = credits.balance, let value = Double(text), value.isFinite, value >= 0 {
                lines.append("按量余额：\(text) 美元")
            }
        }
        if let cap = snapshot.spendCap, let limit = Double(cap.limit), let used = Double(cap.used),
           limit.isFinite, used.isFinite, limit >= 0, used >= 0 {
            lines.append("支出上限：已用 \(cap.used)/\(cap.limit) 美元")
        }
        return lines
    }

    private static func number(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}
