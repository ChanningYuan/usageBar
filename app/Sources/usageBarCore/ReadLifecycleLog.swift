import Foundation

/// Local-only categories shared by initialization diagnostics and any later opt-in telemetry.
/// No account, filesystem, conversation, amount, or arbitrary error text is accepted.
public enum ReadTrigger: String, Sendable, CaseIterable {
    case startup, automatic, manual, retry, account
}

public enum ReadLifecycleKind: String, Sendable, CaseIterable {
    case started, detected, providerFinished, firstResultDisplayed, finished
    case stopRequested, retryRequested, diagnosticPreviewed, diagnosticCopied
}

public struct ReadLifecycleEvent: Sendable, Equatable {
    public let round: Int
    public let elapsed: TimeInterval
    public let kind: ReadLifecycleKind
    public let trigger: ReadTrigger
    public let provider: String?
    public let outcome: ProviderReadOutcome?
    public let failure: ScanFailure?
}

/// A bounded in-memory journal, not a persistent log and not an uploader.
public struct ReadLifecycleLog: Sendable {
    public static let maximumEvents = 128
    public private(set) var events: [ReadLifecycleEvent] = []
    public private(set) var latestRound = 0
    public private(set) var discardedUnfinishedRounds = 0
    private let origin: TimeInterval
    private var triggers: [Int: ReadTrigger] = [:]
    private var unfinishedRounds: Set<Int> = []
    private let allowedProviders: Set<String>

    public init(providerIDs: Set<String>, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        allowedProviders = providerIDs
        origin = now
    }

    @discardableResult
    public mutating func begin(trigger: ReadTrigger,
                               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        latestRound += 1
        triggers[latestRound] = trigger
        unfinishedRounds.insert(latestRound)
        if unfinishedRounds.count > Self.maximumEvents, let oldest = unfinishedRounds.min() {
            unfinishedRounds.remove(oldest)
            triggers.removeValue(forKey: oldest)
            discardedUnfinishedRounds += 1
        }
        record(.started, round: latestRound, now: now)
        return latestRound
    }

    /// A result delivered by the independent account coordinator has an observed result
    /// time, not a measured network start time. Do not invent a `started` event for it.
    public mutating func recordStandalone(_ kind: ReadLifecycleKind, trigger: ReadTrigger,
                                          provider: String? = nil,
                                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard provider == nil || allowedProviders.contains(provider!) else { return }
        latestRound += 1
        triggers[latestRound] = trigger
        record(kind, round: latestRound, provider: provider, now: now)
    }

    var retainedTriggerCount: Int { triggers.count }
    public func trigger(for round: Int) -> ReadTrigger? { triggers[round] }

    /// The caller supplies ownership explicitly; an independent quota read must never
    /// borrow another simultaneous read's round just because its provider matches.
    public mutating func recordFirstResult(round: Int?, provider: String?, originalTrigger: ReadTrigger? = nil,
                                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let round {
            // A bounded pending presentation may outlive the rolling event journal.
            // Restore its captured category, never infer it from the latest round.
            if triggers[round] == nil, let originalTrigger { triggers[round] = originalTrigger }
            record(.firstResultDisplayed, round: round, provider: provider, now: now)
        } else {
            recordStandalone(.firstResultDisplayed, trigger: .account, provider: provider, now: now)
        }
    }

    public mutating func record(_ kind: ReadLifecycleKind, round: Int? = nil,
                                provider: String? = nil, outcome: ProviderReadOutcome? = nil,
                                failure: ScanFailure? = nil,
                                now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let round = round ?? latestRound
        guard round > 0, let trigger = triggers[round] else { return }
        guard provider == nil || allowedProviders.contains(provider!) else { return }
        events.append(ReadLifecycleEvent(round: round, elapsed: max(0, now - origin),
            kind: kind, trigger: trigger, provider: provider, outcome: outcome, failure: failure))
        if kind == .finished { unfinishedRounds.remove(round) }
        if events.count > Self.maximumEvents { events.removeFirst(events.count - Self.maximumEvents) }
        // Keep the trigger of a still-running slow round even after many short retries
        // have evicted its start event. App task ownership bounds concurrent rounds.
        let retainedRounds = Set(events.map(\.round)).union(unfinishedRounds)
        triggers = triggers.filter { retainedRounds.contains($0.key) }
    }

    public func render() -> String {
        var lines = ["本次运行事件（仅内存保留最近 \(Self.maximumEvents) 条）:"]
        if discardedUnfinishedRounds > 0 {
            lines.append("已超出保留范围的早期未结束轮次: \(discardedUnfinishedRounds)")
        }
        for event in events {
            lines.append(String(format: "+%.2fs | 轮次 %d | %@ | 来源 %@ | 工具 %@ | 结果 %@ | 错误 %@",
                event.elapsed, event.round, event.kind.rawValue, event.trigger.rawValue,
                event.provider ?? "all", event.outcome?.rawValue ?? "none", event.failure?.rawValue ?? "none"))
        }
        return lines.joined(separator: "\n")
    }
}
