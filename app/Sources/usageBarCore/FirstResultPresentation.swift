import Foundation

public enum FirstResultKind: String, Sendable, Hashable { case usage, quota }

/// Only categorical ownership is retained here: no paths, account information or amounts.
public struct FirstResultEvidence: Sendable, Equatable {
    public let id: UUID
    public let provider: String
    public let kind: FirstResultKind
    public let round: Int?
    public let trigger: ReadTrigger
}

public struct ResultVisibility: Sendable {
    public let wasDrawn: Bool
    public let windowVisible: Bool
    public let windowUnoccluded: Bool
    public let windowMiniaturized: Bool
    public let viewHidden: Bool
    public let valueFullyVisible: Bool

    public init(wasDrawn: Bool, windowVisible: Bool, windowUnoccluded: Bool,
                windowMiniaturized: Bool, viewHidden: Bool, valueFullyVisible: Bool) {
        self.wasDrawn = wasDrawn; self.windowVisible = windowVisible
        self.windowUnoccluded = windowUnoccluded; self.windowMiniaturized = windowMiniaturized
        self.viewHidden = viewHidden; self.valueFullyVisible = valueFullyVisible
    }

    public var confirmsPresentation: Bool {
        wasDrawn && windowVisible && windowUnoccluded && !windowMiniaturized
            && !viewHidden && valueFullyVisible
    }
}

/// At most two candidates per registered provider. Background readiness is not presentation.
public struct FirstResultPresentation: Sendable {
    private struct Key: Hashable, Sendable { let provider: String; let kind: FirstResultKind }
    private let providers: Set<String>
    private var candidates: [Key: FirstResultEvidence] = [:]
    public private(set) var hasPresented = false
    public var pendingCount: Int { candidates.count }

    public init(providerIDs: Set<String>) { providers = providerIDs }

    public mutating func offer(provider: String, kind: FirstResultKind, round: Int?, trigger: ReadTrigger) {
        guard !hasPresented, providers.contains(provider) else { return }
        candidates[Key(provider: provider, kind: kind)] = FirstResultEvidence(
            id: UUID(), provider: provider, kind: kind, round: round, trigger: trigger)
    }

    public func evidence(provider: String, kind: FirstResultKind) -> FirstResultEvidence? {
        candidates[Key(provider: provider, kind: kind)]
    }

    public mutating func invalidate(provider: String, kind: FirstResultKind) {
        candidates.removeValue(forKey: Key(provider: provider, kind: kind))
    }

    public mutating func confirm(_ evidence: FirstResultEvidence, visibility: ResultVisibility) -> FirstResultEvidence? {
        guard !hasPresented, visibility.confirmsPresentation,
              candidates[Key(provider: evidence.provider, kind: evidence.kind)] == evidence else { return nil }
        hasPresented = true
        candidates.removeAll()
        return evidence
    }
}
