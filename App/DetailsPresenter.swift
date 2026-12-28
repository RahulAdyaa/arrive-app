import AppKit
import HubCore
import SwiftUI

@MainActor
final class DetailsPresenter {
    var onClose: (() -> Void)?
    private let panel = FloatingPanel(shadow: true, allowsKeyboard: true)
    private let model: HubModel
    private let viewport = PanelViewport()
    private var host: NSHostingController<SizedPanel>?

    private func mount() -> NSHostingController<SizedPanel> {
        if let host { return host }
        let host = NSHostingController(rootView: SizedPanel(
            model: model, viewport: viewport,
            resized: { [weak self] in self?.contentChanged() },
            close: { [weak self] in self?.close() }
        ))
        host.sizingOptions = []
        panel.contentView = host.view
        self.host = host
        return host
    }

    private func unmount() {
        panel.contentView = nil
        host = nil
        viewport.log = nil
    }

    private var monitor: Any?
    private var anchor: CGRect = .zero
    private var display: CGRect = .zero
    private var presentation = 0
    private var opening = false
    private var pendingSize: Task<Void, Never>?
    private(set) var isVisible = false {
        didSet { model.agents.usage.setVisible(.details, isVisible) }
    }
    var showingLog: Bool { viewport.log != nil }

    init(model: HubModel) {
        self.model = model
        panel.activeLook = GlassLook.available
        panel.ignoresMouseEvents = true
        panel.cancel = { [weak self] in self?.close() }
        panel.command = { [weak self, weak model] input in
            if input == "w" { self?.close(); return true }
            guard self?.showingLog == false else { return false }
            return model?.handlePanelCommand(input) ?? false
        }
        panel.title = "Arrive"
    }

    func toggle(anchor: CGRect, screen: NSScreen, fromHeight: CGFloat = 0) {
        if isVisible && display == screen.visibleFrame { close() }
        else { show(anchor: anchor, screen: screen, fromHeight: fromHeight) }
    }

    func show(anchor: CGRect, screen: NSScreen, fromHeight: CGFloat = 0, logKey: ActivityKey? = nil) {
        presentation += 1
        let id = presentation
        pendingSize?.cancel()
        // Resolve at click time. A queued message may outlive its capture.
        viewport.log = logKey.flatMap { CapturedLog(key: $0, model: model) }
        if logKey != nil && !showingLog { model.showNotice("This error log is no longer available.") }
        let camera = model.hideNotch ? nil : NotchPlacement(screen: screen)
        self.anchor = camera?.frame ?? anchor
        display = screen.visibleFrame
        model.shelf.refresh()
        viewport.frozenAt = .now
        let host = mount()
        let limit = targetFrame(height: display.height).size
        if host.rootView.limit != limit { host.rootView.limit = limit }

        // Resolve the natural height before ordering the window on screen.
        // The reveal only transforms SwiftUI content inside this exact frame.
        opening = true
        placeContent()
        host.view.layoutSubtreeIfNeeded()
        isVisible = true
        panel.ignoresMouseEvents = false
        panel.makeKeyAndOrderFront(nil)
        let duration = fromHeight > 0 ? 0.18 : 0.26
        withAnimation(animation(duration)) {
            viewport.isOpen = true
        } completion: { [weak self] in
            guard let self, self.presentation == id else { return }
            self.opening = false
            self.viewport.frozenAt = nil
            self.contentChanged()
        }
        if monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                [weak self] _ in self?.close()
            }
        }
    }

    private func animation(_ duration: TimeInterval) -> Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeInOut(duration: 0.2) : .smooth(duration: duration)
    }

    private func targetFrame(height: CGFloat) -> CGRect {
        NotchPlacement.panelFrame(size: CGSize(width: NotchPlacement.menuWidth, height: height),
                                  anchor: anchor, display: display)
    }

    private func placeContent() {
        guard let host else { return }
        let height = host.sizeThatFits(in: host.rootView.limit).height
        guard height.isFinite, height > 0 else { return }
        let frame = targetFrame(height: ceil(height))
        if panel.frame != frame { panel.setFrame(frame, display: false) }
    }

    private func contentChanged() {
        guard isVisible, !opening else { return }
        // Coalesce layout notifications from a single animated list update.
        // Never forward intermediate view heights to the window server.
        pendingSize?.cancel()
        pendingSize = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(40)) }
            catch { return }
            guard let self, self.isVisible, !self.opening else { return }
            self.placeContent()
        }
    }

    func close(animated: Bool = true) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard isVisible || !animated else { return }
        presentation += 1
        let id = presentation
        pendingSize?.cancel()
        opening = false
        viewport.frozenAt = .now
        isVisible = false
        panel.ignoresMouseEvents = true
        panel.resignKey()
        guard animated else {
            viewport.isOpen = false
            panel.orderOut(nil)
            unmount()
            onClose?()
            return
        }
        withAnimation(animation(0.18)) {
            viewport.isOpen = false
        } completion: { [weak self, panel] in
            // A rapid reopen supersedes the previous close. If the presenter
            // was released in the meantime, its window still needs to retire.
            if let self, self.presentation != id { return }
            panel.orderOut(nil)
            self?.unmount()
            self?.onClose?()
        }
    }
}

@MainActor
private final class PanelViewport: ObservableObject {
    @Published var log: CapturedLog?
    @Published var isOpen = false
    @Published var frozenAt: Date? = .now
}

private struct SizedPanel: View {
    let model: HubModel
    @ObservedObject var viewport: PanelViewport
    var limit = CGSize(width: NotchPlacement.menuWidth, height: 600)
    let resized: () -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        ActivityPanel(model: model, limit: limit, close: close,
                      solid: solid,
                      glass: .pick(available: GlassLook.available, solid: solid, contrast: contrast == .increased),
                      increasedContrast: contrast == .increased, snapshotDate: viewport.frozenAt,
                      playbackEnabled: viewport.isOpen && viewport.frozenAt == nil,
                      log: viewport.log, back: { viewport.log = nil })
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { _ in resized() }
            .scaleEffect(reduced || viewport.isOpen ? 1 : 0.96, anchor: .top)
            .opacity(viewport.isOpen ? 1 : 0)
    }
}
