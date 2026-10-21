import Foundation

/// Small ownership state for all phases of a provider read, including network follow-up.
/// Keep this value on the same actor as the tasks it controls (the UI uses MainActor).
public struct ProviderReadTickets: Sendable {
    public struct Ticket: Sendable, Equatable, Hashable {
        fileprivate let value: UUID
    }

    private var active: [String: Ticket] = [:]
    private var stopping: Set<String> = []
    private var stalled: Set<String> = []
    public struct DeferredRetry: Sendable, Equatable {
        public let forceAccountRead: Bool
        public let trigger: ReadTrigger
    }
    private var retriesAfterStop: [String: DeferredRetry] = [:]
    public private(set) var mergedCount = 0

    public init() {}

    public var activeIDs: Set<String> { Set(active.keys) }

    /// 正在读、且没判「无响应」的工具：只有它们算「正在读取」、挡整体刷新
    public var busyIDs: Set<String> { activeIDs.subtracting(stalled) }

    /// 读取长时间没有进展（spec A4，见 `ScanContext.stallLimit`）：已叫停，但卡住的那一步还没真正结束。
    /// 读取权仍由它占着，同一个工具不会再起一份（不然每次刷新再弹一个授权框）；不再算正在读，别的工具和整体刷新照常。
    /// 期间有人要求重读，排到它真正结束之后（同「停止中」）。
    public mutating func markStalled(_ id: String) {
        guard active[id] != nil else { return }
        stalled.insert(id)
        stopping.insert(id)
    }

    public func isStalled(_ id: String) -> Bool { stalled.contains(id) }

    /// A duplicate request merges into the existing read. Different providers remain independent.
    public mutating func begin(_ id: String) -> Ticket? {
        guard active[id] == nil else {
            mergedCount += 1
            return nil
        }
        let ticket = Ticket(value: UUID())
        active[id] = ticket
        return ticket
    }

    public mutating func markStopping(_ id: String) {
        if active[id] != nil { stopping.insert(id) }
    }

    /// Only an explicitly stopping read may queue one replacement. Ordinary duplicates merge.
    @discardableResult
    public mutating func retryAfterStop(_ id: String, forceAccountRead: Bool, trigger: ReadTrigger) -> Bool {
        guard active[id] != nil, stopping.contains(id) else { return false }
        retriesAfterStop[id] = DeferredRetry(
            forceAccountRead: forceAccountRead || (retriesAfterStop[id]?.forceAccountRead ?? false),
            trigger: trigger)
        return true
    }

    public mutating func discardRetry(_ id: String) { retriesAfterStop.removeValue(forKey: id) }

    public mutating func takeRetryAfterFinish(_ id: String) -> DeferredRetry? {
        guard active[id] == nil else { return nil }
        return retriesAfterStop.removeValue(forKey: id)
    }

    /// Cancel the actual work first; release only after it acknowledges completion/stopping.
    /// An old callback can never release a newer read of the same provider.
    @discardableResult
    public mutating func finish(_ id: String, ticket: Ticket) -> Bool {
        guard isCurrent(id, ticket: ticket) else { return false }
        active.removeValue(forKey: id)
        stopping.remove(id)
        stalled.remove(id)
        return true
    }

    public func isCurrent(_ id: String, ticket: Ticket) -> Bool {
        active[id] == ticket
    }
}
