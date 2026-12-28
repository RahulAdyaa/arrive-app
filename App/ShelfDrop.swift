import AppKit
import QuartzCore
import SwiftUI

/// The place to drop files, below the camera. A window of its own that exists
/// on screen only while a file is dragged close to the notch.
@MainActor
final class ShelfDrop {
    let panel = FloatingPanel(shadow: false)
    let view: ShelfDropView
    private weak var model: HubModel?
    private let board: NSPasteboard
    private let placement: () -> NotchPlacement?
    private let pressed: () -> Bool
    private let orderFront: Bool
    private let look: @MainActor () -> GlassLook?
    private let reduceMotion: @MainActor () -> Bool
    private var monitor: Any?
    private var seen: Int
    private var watch: Task<Void, Never>?
    private var released = 0
    /// The drag that the area was prepared for.
    private var prepared: Int?
    private(set) var isOpen = false
    var isListening: Bool { monitor != nil }

    init(model: HubModel, board: NSPasteboard = NSPasteboard(name: .drag),
         placement: @escaping () -> NotchPlacement? = { NSScreen.screens.lazy.compactMap { NotchPlacement(screen: $0) }.first },
         pressed: @escaping () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }, orderFront: Bool = true,
         look: (@MainActor () -> GlassLook?)? = nil,
         reduceMotion: @escaping @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
        self.model = model
        self.board = board
        self.placement = placement
        self.pressed = pressed
        self.orderFront = orderFront
        self.look = look ?? { .system }
        self.reduceMotion = reduceMotion
        seen = board.changeCount
        view = ShelfDropView(shelf: model.shelf)
        panel.contentView = view
        panel.activeLook = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        view.onTaken = { [weak self] in self?.finish() }
        view.onEnded = { [weak self] in
            guard let self, self.isOpen else { return }
            // The same press must not open it again.
            self.seen = self.board.changeCount
            self.close()
        }
    }

    func sync() {
        let wanted = model?.showShelf == true && model?.hideNotch == false
        if wanted, monitor == nil {
            seen = board.changeCount
            // Other apps only, never a key. Of a click it uses nothing but that it happened.
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { [weak self] event in
                let isDrag = event.type == .leftMouseDragged
                MainActor.assumeIsolated { if isDrag { self?.dragged(at: NSEvent.mouseLocation) } else { self?.mouseDown() } }
            }
        } else if !wanted, monitor != nil {
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
            close(animated: false)
        }
    }

    /// A drag puts its files on the clipboard after this. Anything that is
    /// there already belongs to an earlier one.
    func mouseDown() { seen = board.changeCount }

    func dragged(at point: CGPoint) {
        // Only the count and the kind. The files are read once they're dropped.
        guard board.changeCount != seen, let place = placement() else { return }
        // It opens before the file gets there, and lets go a little later.
        let reach: CGFloat = isOpen ? 210 : 150
        let near = CGRect(x: place.frame.minX - reach, y: place.frame.minY - reach,
                          width: place.frame.width + 2 * reach, height: place.frame.height + reach + 1).contains(point)
        if isOpen, !view.stage.isKept {
            if near { panel.ignoresMouseEvents = !place.dropShape.contains(point) } else { close() }
            return
        }
        guard near else {
            // Building the glass takes a few frames, so do it while a file is
            // still on its way. Without a file, it may not be there yet.
            if prepared != board.changeCount, board.types?.contains(.fileURL) == true {
                prepared = board.changeCount
                let area = place.dropArea
                if panel.frame != area.windowFrame { panel.setFrame(area.windowFrame, display: false) }
                view.prepare(area, look: look())
            }
            return
        }
        guard board.types?.contains(.fileURL) == true else { seen = board.changeCount; return }
        isOpen = true
        released = 0
        let area = place.dropArea
        if panel.frame != area.windowFrame { panel.setFrame(area.windowFrame, display: false) }
        view.open(area, look: look(), reduceMotion: reduceMotion())
        panel.ignoresMouseEvents = !place.dropShape.contains(point)
        if orderFront { panel.orderFrontRegardless() }
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.check()
            }
        }
    }

    /// Escape and a drop somewhere else send nothing, so look at the button.
    /// Over the area, macOS may still be handing over the file.
    func check() {
        guard isOpen, !view.stage.isKept else { return }
        released = pressed() ? 0 : released + 1
        if released > (view.stage == .over ? 10 : 0) { close() }
    }

    private func finish() {
        // What was dropped is safe, so clicks go to the notch again.
        panel.ignoresMouseEvents = true
        // This file is done. Only a new drag opens the area again.
        seen = board.changeCount
        watch?.cancel()
        watch = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
            self?.close()
        }
    }

    func close(animated: Bool = true) {
        watch?.cancel()
        watch = nil
        guard isOpen || !animated else { return }
        isOpen = false
        panel.ignoresMouseEvents = true
        view.close(animated: animated) { [weak self] in self?.panel.orderOut(nil) }
    }
}

/// The notch's own shape and spring, small enough for a file. The glass lies
/// still while Core Animation moves its mask, the black and the text.
@MainActor
final class ShelfDropView: NSView {
    enum Stage: Equatable {
        case ready, over, kept(Int)
        var isKept: Bool { if case .kept = self { true } else { false } }
    }

    private let shelf: FileShelf
    private let content = ShelfDropContent()
    private let whole = NSView(), cover = NSView(), crop = NSView()
    private let black = NotchSilhouette(), edge = NotchSilhouette()
    private let label: NSHostingView<ShelfDropLabel>
    /// Kept between openings. Its window is off screen then.
    private(set) var glass: NotchGlass?
    private var placement: NotchPlacement?
    private var motion: NotchMotion?
    private var started: CFTimeInterval = 0
    private var generation = 0
    private var reduced = false
    private var isOpen = false
    var stage: Stage { content.stage }
    var icons: [NSImage] { content.icons }
    var onTaken: (() -> Void)?
    var onEnded: (() -> Void)?

    init(shelf: FileShelf) {
        self.shelf = shelf
        label = NSHostingView(rootView: ShelfDropLabel(content: content))
        super.init(frame: .zero)
        label.sizingOptions = []
        for view in [self, whole, cover, crop, label] { view.wantsLayer = true }
        for view in [whole, cover, crop] { view.autoresizingMask = [.width, .height] }
        addSubview(whole)
        whole.addSubview(cover)
        cover.layer?.addSublayer(black.layer)
        // The text never shows outside the moving shape.
        crop.layer?.mask = edge.layer
        whole.addSubview(crop)
        crop.addSubview(label)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    private var rate: CAFrameRateRange {
        let most = Float(max(60, window?.screen?.maximumFramesPerSecond ?? 60))
        return CAFrameRateRange(minimum: most, maximum: most, preferred: most)
    }

    /// What is on screen now, from the camera's size (0) to fully open (1).
    var progress: CGFloat { presented.first }
    private var presented: NotchMotion.Position {
        motion?.value(at: CACurrentMediaTime() - started) ?? (isOpen ? Self.full : .zero)
    }
    #if DEBUG
    /// What Core Animation shows, for measuring it.
    var drawnProgress: CGFloat { placement?.position(of: (black.body.presentation() ?? black.body).bounds.size).first ?? 0 }
    #endif
    private static let full = NotchMotion.Position(1, NotchPlacement.dropDepth)

    // MARK: Opening and closing

    func open(_ place: NotchPlacement, look: GlassLook?, reduceMotion: Bool) {
        let fresh = placement != place || motion == nil && !isOpen
        show(.ready)
        guard fresh || !isOpen else { return }
        reduced = reduceMotion
        if fresh { still { arrange(place, look) } }
        move(to: true) {}
    }

    /// Everything that takes time, while the area is still off screen.
    func prepare(_ place: NotchPlacement, look: GlassLook?) {
        guard !isOpen, motion == nil else { return }
        still { arrange(place, look) }
        layoutSubtreeIfNeeded()
    }

    private func arrange(_ place: NotchPlacement, _ look: GlassLook?) {
        placement = place
        let bounds = CGRect(origin: .zero, size: place.windowFrame.size)
        for view in [self, whole, cover, crop] where view.frame != bounds { view.frame = bounds }
        label.frame = CGRect(x: (bounds.width - place.platformWidth) / 2 + 12,
                             y: bounds.height - place.frame.height - NotchPlacement.dropDepth,
                             width: place.platformWidth - 24, height: NotchPlacement.dropDepth)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        black.layout(place, in: bounds, scale: scale)
        edge.layout(place, in: bounds, scale: scale)
        for shape in [black, edge] { shape.pose(.zero, place) }
        if look == nil {
            glass?.removeFromSuperview()
            glass = nil
        }
        if let look {
            let next = glass ?? NotchGlass()
            if glass == nil { whole.addSubview(next, positioned: .below, relativeTo: cover) }
            next.show(look, place.outline(at: Self.full))
            next.layout(place, in: bounds, scale: scale)
            next.mask.pose(.zero, place)
            next.surround.opacity = 0
            next.masked = true
            glass = next
        }
        black.layer.opacity = 1
        label.layer?.opacity = 0
        label.layer?.transform = Self.scaled(0.9, label)
        whole.layer?.opacity = 1
        whole.layer?.transform = CATransform3DIdentity
    }

    func close(animated: Bool, done: @escaping @MainActor () -> Void) {
        guard animated, placement != nil else {
            generation &+= 1
            motion = nil
            isOpen = false
            still { if let placement { arrange(placement, glass?.look) } }
            done()
            return
        }
        move(to: false, done)
    }

    private func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [black.layer, label.layer, whole.layer, glass?.surround] { layer?.removeAllAnimations() }
        for shape in [black, edge] { shape.clearAnimations() }
        glass?.mask.clearAnimations()
        change()
        CATransaction.commit()
    }

    private func move(to open: Bool, _ done: @escaping @MainActor () -> Void) {
        guard let placement else { return }
        func shown(_ layer: CALayer?) -> Float { (layer?.presentation() ?? layer)?.opacity ?? 0 }
        let from = presented
        let velocity = motion?.velocity(at: CACurrentMediaTime() - started) ?? .zero
        let target: NotchMotion.Position = open ? Self.full : .zero
        let plan = NotchMotion(from: from, to: target, velocity: velocity)
        let melted = shown(black.layer), text = shown(label.layer), whole = shown(self.whole.layer)
        let place = label.layer?.presentation()?.transform ?? label.layer?.transform ?? CATransform3DIdentity
        let size = self.whole.layer?.presentation()?.transform ?? CATransform3DIdentity
        isOpen = open
        generation &+= 1
        let token = generation
        started = CACurrentMediaTime()
        motion = reduced ? nil : plan
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.motion = nil
                if !open {
                    self.still { self.arrange(placement, self.glass?.look) }
                    done()
                }
            }
        }
        defer { CATransaction.commit() }
        still {
            let shapes = [black, edge, glass?.mask].compactMap { $0 }
            // Without motion the full shape only fades.
            if open || !reduced { shapes.forEach { $0.pose(target, placement) } }
            black.layer.opacity = open && glass != nil ? 0 : (reduced && glass != nil ? 0 : 1)
            glass?.surround.opacity = open ? 1 : 0
            label.layer?.opacity = open ? 1 : 0
            self.whole.layer?.opacity = reduced && !open ? 0 : 1
            self.whole.layer?.transform = CATransform3DIdentity
            // The text comes down with the shape and is drawn back up into it.
            label.layer?.transform = open || reduced ? CATransform3DIdentity : Self.scaled(0.7, label)
            guard !reduced else {
                fade(self.whole.layer, from: open ? (from.first > 0 ? whole : 0) : whole, for: NotchMotion.fadeDuration)
                return
            }
            shapes.forEach { $0.move(plan, placement, rate: rate) }
            let left = Double(max(0, 1 - from.first))
            if glass != nil {
                fade(black.layer, from: melted, after: open ? 0.11 * left : 0, for: open ? 0.25 : 0.1)
                if open { fade(glass?.surround, from: 0, after: plan.duration - 0.2, for: 0.2) }
            }
            fade(label.layer, from: text, after: open ? 0.13 * left : 0, for: open ? 0.22 : 0.16)
            spring(label.layer, from: place, response: open ? 0.42 : 0.34, damping: open ? 0.8 : 1)
            if !CATransform3DIsIdentity(size) { spring(self.whole.layer, from: size, response: 0.3, damping: 1) }
        }
    }

    private func fade(_ layer: CALayer?, from: Float, after delay: Double = 0, for length: Double) {
        guard let layer, from != layer.opacity else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = layer.opacity
        fade.duration = length
        fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        fade.fillMode = .backwards
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.preferredFrameRateRange = rate
        layer.add(fade, forKey: "opacity")
    }

    private func spring(_ layer: CALayer?, from: CATransform3D, response: Double, damping: Double) {
        guard let layer else { return }
        let spring = CASpringAnimation(keyPath: "transform")
        let speed = 2 * Double.pi / response
        spring.stiffness = speed * speed
        spring.damping = 2 * damping * speed
        spring.fromValue = NSValue(caTransform3D: from)
        spring.toValue = NSValue(caTransform3D: layer.transform)
        spring.duration = spring.settlingDuration
        spring.preferredFrameRateRange = rate
        layer.add(spring, forKey: "transform")
    }

    /// About the middle of the upper edge, so the camera stays covered.
    private static func scaled(_ scale: CGFloat, _ view: NSView) -> CATransform3D {
        let anchor = view.layer?.anchorPoint ?? .zero, size = view.bounds.size
        var t = CATransform3DMakeScale(scale, scale, 1)
        t.m41 = (1 - scale) * (0.5 - anchor.x) * size.width
        t.m42 = (1 - scale) * (1 - anchor.y) * size.height
        return t
    }

    // MARK: The file

    func show(_ stage: Stage) {
        guard content.stage != stage else { return }
        if !stage.isKept { content.icons = [] }
        content.still = reduced
        content.stage = stage
        guard !reduced, isOpen, let layer = whole.layer else { return }
        // The area leans towards a file and settles once it has it.
        let from = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = stage == .over ? Self.scaled(1.05, whole) : CATransform3DIdentity
        spring(layer, from: from, response: 0.34, damping: stage.isKept ? 0.55 : 0.7)
        CATransaction.commit()
    }

    /// Never a move: whoever drags the file keeps it.
    func operation(for board: NSPasteboard, allowed: NSDragOperation) -> NSDragOperation {
        guard board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        return [NSDragOperation.copy, .link, .generic].first { allowed.contains($0) } ?? []
    }

    func take(_ board: NSPasteboard) -> Bool {
        let count = shelf.add(FileShelf.urls(on: board))
        guard count > 0 else { return false }
        content.icons = shelf.files.prefix(min(count, 3)).map { NSWorkspace.shared.icon(forFile: $0.url.path) }
        show(.kept(count))
        onTaken?()
        return true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let next = operation(for: sender.draggingPasteboard, allowed: sender.draggingSourceOperationMask)
        if next != [] {
            show(.over)
            if sender.numberOfValidItemsForDrop > 1 { sender.draggingFormation = .pile }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        return next
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        operation(for: sender.draggingPasteboard, allowed: sender.draggingSourceOperationMask)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { show(.ready) }

    /// macOS tells the area it was over when a drag ends, also after Escape.
    func ended() { if !stage.isKept { onEnded?() } }
    override func draggingEnded(_ sender: NSDraggingInfo) { ended() }

    /// The file flies into its place instead of vanishing under the pointer.
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        sender.animatesToDestination = !reduced
        return true
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let slot = CGRect(x: label.frame.minX + content.slot.minX, y: label.frame.maxY - content.slot.maxY,
                          width: content.slot.width, height: content.slot.height)
        guard take(sender.draggingPasteboard) else { return false }
        if !reduced, !slot.isEmpty {
            sender.enumerateDraggingItems(options: [], for: self, classes: [NSURL.self], searchOptions: [:]) { item, _, _ in
                item.draggingFrame = slot
            }
        }
        return true
    }
}

@MainActor
final class ShelfDropContent: ObservableObject {
    @Published var stage: ShelfDropView.Stage
    @Published var icons: [NSImage]
    var still = false
    /// Where the icon is, from the label's upper left corner.
    var slot = CGRect.zero

    init(stage: ShelfDropView.Stage = .ready, icons: [NSImage] = []) {
        self.stage = stage
        self.icons = icons
    }
}

struct ShelfDropLabel: View {
    @ObservedObject var content: ShelfDropContent
    private var stage: ShelfDropView.Stage { content.stage }
    private var spring: Animation? { content.still ? nil : .spring(response: 0.34, dampingFraction: 0.68) }

    private var text: String {
        switch stage {
        case .ready: "Drop to keep here"
        case .over: "Let go to keep"
        case .kept(let count): count == 1 ? "Kept · click the notch" : "\(count) kept · click the notch"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                if content.icons.isEmpty {
                    Image(systemName: stage == .over ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                        .font(.system(size: 21, weight: .medium))
                        .scaleEffect(stage == .over ? 1.18 : 1)
                        .transition(.opacity)
                } else {
                    kept.transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .frame(width: 34, height: 34)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { content.slot = $0 }
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.8)
                .id(text)
                .transition(.opacity)
        }
        .foregroundStyle(stage == .ready ? Color.white.opacity(0.8) : .white)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            ZStack {
                shape.fill(.white.opacity(stage == .over ? 0.14 : 0))
                shape.strokeBorder(.white.opacity(stage == .ready ? 0.3 : 0),
                                   style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 5]))
                shape.strokeBorder(.white.opacity(stage == .over ? 0.7 : 0), lineWidth: 1.5)
            }
            .padding(.horizontal, 9).padding(.top, 5).padding(.bottom, 9)
        }
        .padding(.top, 1)
        .animation(spring, value: stage)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    /// The real icons, fanned out, and a check that they are safe.
    private var kept: some View {
        let count = content.icons.count
        return ZStack {
            ForEach(content.icons.indices.reversed(), id: \.self) { index in
                let turn = Double(index) - Double(count - 1) / 2
                Image(nsImage: content.icons[index]).resizable().frame(width: 32, height: 32)
                    .rotationEffect(.degrees(turn * 9)).offset(x: turn * 6)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .bold))
                .symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                .offset(x: 5, y: 3)
        }
    }
}
