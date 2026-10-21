import AppKit
import SwiftUI
import usageBarCore

/// A background probe attached to an actual result value, never to a loading/empty container.
/// Constructing SwiftUI/NSHostingView, or merely receiving a window event, does not confirm it.
struct ResultVisibilityProbe: NSViewRepresentable {
    let evidence: FirstResultEvidence
    let onVisible: @MainActor (FirstResultEvidence, ResultVisibility) -> Void

    func makeNSView(context: Context) -> ResultVisibilityNSView {
        let view = ResultVisibilityNSView()
        view.configure(evidence: evidence, onVisible: onVisible)
        return view
    }

    func updateNSView(_ view: ResultVisibilityNSView, context: Context) {
        view.configure(evidence: evidence, onVisible: onVisible)
    }

    static func dismantleNSView(_ view: ResultVisibilityNSView, coordinator: ()) { view.stopObserving() }
}

@MainActor
final class ResultVisibilityNSView: NSView {
    private var evidence: FirstResultEvidence?
    private var onVisible: (@MainActor (FirstResultEvidence, ResultVisibility) -> Void)?
    private var queuedID: UUID?
    private var deliveredID: UUID?
    private var observers: [NSObjectProtocol] = []

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(evidence: FirstResultEvidence,
                   onVisible: @escaping @MainActor (FirstResultEvidence, ResultVisibility) -> Void) {
        if self.evidence?.id != evidence.id { deliveredID = nil; queuedID = nil }
        self.evidence = evidence
        self.onVisible = onVisible
        if deliveredID != evidence.id { needsDisplay = true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.needsDisplay = true }
            })
        }
        needsDisplay = true
    }

    func stopObserving() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        queuedID = nil
    }

    private func visibility() -> ResultVisibility {
        ResultVisibility(wasDrawn: true, windowVisible: window?.isVisible == true && (window?.alphaValue ?? 0) > 0,
            windowUnoccluded: window?.occlusionState.contains(.visible) == true && window?.attachedSheet == nil,
            windowMiniaturized: window?.isMiniaturized ?? true,
            viewHidden: isHiddenOrHasHiddenAncestor,
            valueFullyVisible: bounds.width > 0 && bounds.height > 0 && visibleRect.contains(bounds))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let evidence, deliveredID != evidence.id, queuedID != evidence.id,
              visibility().confirmsPresentation else { return }
        queuedID = evidence.id
        // Do not publish ObservableObject changes during SwiftUI/AppKit drawing.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.queuedID == evidence.id else { return }
            self.queuedID = nil
            guard self.evidence == evidence, self.deliveredID != evidence.id else { return }
            let currentVisibility = self.visibility()
            guard currentVisibility.confirmsPresentation else { return }
            self.deliveredID = evidence.id
            self.onVisible?(evidence, currentVisibility)
        }
    }
}

extension View {
    @MainActor
    func confirmsFirstResult(_ evidence: FirstResultEvidence?, model: UsageViewModel) -> some View {
        background {
            if let evidence {
                ResultVisibilityProbe(evidence: evidence) { evidence, visibility in
                    model.confirmFirstResultDisplayed(evidence, visibility: visibility)
                }
            }
        }
    }
}
