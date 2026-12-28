import AppKit
import HubCore
import SwiftUI
import QuartzCore

/// Keep AppKit's view geometry fixed. Core Animation draws the silhouette
/// directly behind a live, interactive SwiftUI hierarchy.
@MainActor
final class NotchHostingView: NSView {
    private let hosting: NSHostingView<NotchButton>
    private let platform = NSView()
    private let rows = NSView()
    private let camera = CALayer()
    private let attentionDot = CALayer()
    var onOpenAgent: ((NotchEvent) -> Void)?
    /// A card's job, unless a click has nowhere to go but the panel.
    var onOpenJob: ((ActivityKey) -> Void)?
    var opensJob: (ActivityKey) -> Bool = { _ in false }
    private var openJob: ActivityKey? {
        guard let event, event.agentID == nil, event.kind != .ring, let key = event.key, opensJob(key) else { return nil }
        return key
    }

    func showAttention(_ visible: Bool) {
        let hidden = !visible
        guard let placement = rootView.content.placement, attentionDot.isHidden != hidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        attentionDot.isHidden = hidden
        layoutCamera(placement)
    }

    /// One continuous camera outline keeps the lower edge flat all the way
    /// to the dot. Its extra width never enters the spring's measurements.
    private func layoutCamera(_ placement: NotchPlacement) {
        let extra: CGFloat = attentionDot.isHidden ? 0 : NotchPlacement.markExtension
        let frame = placement.frame
        // Place the upper corner arcs above the top of the display.
        camera.frame = CGRect(x: frame.minX - placement.windowFrame.minX, y: bounds.height - frame.height,
                              width: frame.width + extra, height: frame.height + camera.cornerRadius)
        camera.isHidden = !rootView.content.reduceMotion && attentionDot.isHidden
        attentionDot.frame = CGRect(x: frame.maxX - placement.windowFrame.minX + extra / 2 - 4,
                                    y: bounds.height - frame.height / 2 - 4, width: 8, height: 8)
    }

    private lazy var labels = WingContent(in: platform)
    private(set) var event: NotchEvent?
    var onViewLog: (() -> Void)?
    var onStopRing: (() -> Void)?

    private var frameRate: CAFrameRateRange {
        let maxHz = window?.screen?.maximumFramesPerSecond ?? 0
        let hz = Float(maxHz > 0 ? maxHz : 60)
        return CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
    }

    private let cropLayer = CALayer()
    private let black = NotchSilhouette()
    private var backdrop: CALayer { black.layer }
    private var body: CALayer { black.body }
    private var shoulders: [CAShapeLayer] { black.shoulders }
    /// Below the black shape, and only while something is open.
    private(set) var glass: NotchGlass?
    private var motion: NotchMotion?
    /// The width of the layout that is open, kept until it has closed.
    private var shape: NotchPlacement?
    private var started: CFTimeInterval = 0
    private var generation = 0

    let rootView: NotchButton
    var onPointer: ((NSPoint?) -> Void)?

    init(rootView: NotchButton) {
        self.rootView = rootView
        hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        super.init(frame: .zero)
        wantsLayer = true
        platform.wantsLayer = true
        rows.wantsLayer = true
        camera.backgroundColor = NSColor.black.cgColor
        camera.cornerRadius = 8
        layer?.addSublayer(camera)
        attentionDot.isHidden = true
        attentionDot.backgroundColor = CGColor(srgbRed: 1, green: 0.71, blue: 0.25, alpha: 1)
        attentionDot.cornerRadius = 4
        layer?.addSublayer(attentionDot)
        addSubview(platform)
        backdrop.zPosition = -1
        platform.layer?.addSublayer(backdrop)
        platform.addSubview(rows)
        rows.addSubview(hosting)
        labels.onPill = { [weak self] item in
            guard self?.event == item else { return }
            self?.pressPill()
        }
        for view in [platform, rows, hosting] {
            view.autoresizingMask = [.width, .height]
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The same presented geometry drives pointer tests and the motion probe.
    /// A model-layer path alone would jump straight to the new destination.
    private var presented: (position: NotchMotion.Position, stretch: CGFloat) {
        guard let placement = shape else { return (.zero, 0) }
        let layer = motion == nil ? body : (body.presentation() ?? body)
        let size = layer.bounds.size
        guard event != nil || (motion?.fromWings ?? 0) > 0 else {
            return (placement.position(of: size), 0)
        }
        // An ordinary event has a single axis. During the handoff to rows,
        // the animated shoulder scale and radius resolve the two springs.
        if motion == nil || (motion?.target.first == 0 && motion?.origin.first == 0) {
            return (.zero, max(0, (size.width - placement.frame.width) / placement.wings.bodyExpansion))
        }
        let shoulder = shoulders[0].presentation() ?? shoulders[0]
        let scale = shoulder.transform.m11
        let fraction = placement.wings.shoulder / 12
        let radiusChange = NotchPeek.radius - 8
        let stretch = max(0, (layer.cornerRadius - 8 - radiusChange * scale) /
            (placement.wings.radius - 8 - radiusChange * fraction))
        let rows = max(0, scale - fraction * stretch)
        let depth = max(0, size.height - placement.frame.height - placement.wings.depth * stretch)
        return (.init(rows, depth), stretch)
    }

    var presentedPath: CGPath? {
        if !attentionDot.isHidden, motion == nil, event == nil, !rootView.content.isOpen {
            let size = CGSize(width: camera.frame.width, height: camera.frame.height - camera.cornerRadius)
            return NotchOutline(camera: size, offset: camera.frame.midX - bounds.midX,
                                platformWidth: bounds.width, progress: 0, depth: 0).path(in: bounds).cgPath
        }
        let pose = presented
        return shape?.path(at: pose.position, stretch: pose.stretch)
    }

    var presentedProgress: CGFloat {
        let pose = presented
        return pose.position.first + pose.stretch
    }

    private func transform(_ reveal: CGFloat, _ placement: NotchPlacement) -> CATransform3D {
        let s = 0.96 + 0.04 * reveal
        var t = CATransform3DMakeScale(s, s, 1)
        // Scale about the center of the camera's lower edge.
        t.m41 = (1 - s) * (placement.frame.midX - placement.windowFrame.midX)
        t.m42 = (1 - s) * (bounds.midY - placement.frame.height)
        return t
    }

    /// Rebuild static geometry only on placement, immediate reset or a
    /// motion preference change. Never write the window frame from here.
    func synchronize(event: NotchEvent? = nil) {
        self.event = event
        generation &+= 1
        motion = nil
        let content = rootView.content
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        clearAnimations()
        shape = content.placement?.opened(for: content.snapshot?.layout)
        guard let placement = shape else { return }
        for view in [platform, rows, hosting] where view.frame != bounds { view.frame = bounds }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        black.layout(placement, in: bounds, scale: scale)
        camera.contentsScale = scale
        if content.look == nil || !(content.isOpen || event != nil) { removeGlass() }
        else { showGlass(placement) }
        glass?.masked = false
        labels.layout(placement)
        if let event { labels.show(event, look: content.look, reduced: content.reduceMotion, crossfade: false, speed: 1) }
        layoutCamera(placement)
        installTarget(placement)
    }

    private func clearAnimations() {
        black.clearAnimations()
        backdrop.removeAnimation(forKey: "melt")
        glass?.mask.clearAnimations()
        glass?.surround.removeAnimation(forKey: "shadow")
        platform.layer?.removeAnimation(forKey: "fade")
        rows.layer?.removeAnimation(forKey: "reveal")
        cropLayer.removeAllAnimations()
        rows.layer?.mask = nil
    }

    private func target() -> (position: NotchMotion.Position, stretch: CGFloat) {
        let content = rootView.content
        return (content.isOpen ? .init(1, content.snapshot?.height ?? 0) : .zero, event == nil ? 0 : 1)
    }

    /// At its final size from the start. While one open size turns into
    /// another, it covers both until the motion has settled.
    private func showGlass(_ placement: NotchPlacement, covering: Bool = false,
                           for next: (position: NotchMotion.Position, stretch: CGFloat)? = nil) {
        guard let look = rootView.content.look else { return }
        let view = glass ?? NotchGlass()
        if glass == nil {
            glass = view
            platform.addSubview(view, positioned: .below, relativeTo: rows)
            view.layer?.zPosition = -2
        }
        view.layout(placement, in: bounds, scale: backdrop.contentsScale)
        let goal = next ?? target()
        var shape = placement.outline(at: goal.position, stretch: goal.stretch)
        if covering, let old = view.shape, old.progress == shape.progress, old.stretch == shape.stretch {
            shape.depth = max(shape.depth, old.depth)
        }
        view.show(look, shape)
    }

    /// Building the glass takes about two frames. That happens while the
    /// pointer rests or an event warms up, unseen below the black notch.
    func prepareGlass(for event: NotchEvent? = nil) {
        let content = rootView.content
        guard glass == nil, motion == nil, self.event == nil, !content.isOpen, content.look != nil,
              let placement = content.placement?.opened(for: content.snapshot?.layout) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        showGlass(placement, for: event == nil ? (.init(1, content.snapshot?.height ?? 0), 0) : (.zero, 1))
        glass?.masked = true
        installTarget(placement)
    }

    /// The pointer left again, or the event was dropped.
    func dropGlass() {
        if motion == nil, event == nil, !rootView.content.isOpen { removeGlass() }
    }

    private func removeGlass() {
        glass?.removeFromSuperview()
        glass = nil
    }

    private func installTarget(_ placement: NotchPlacement) {
        let content = rootView.content
        let expanded = content.isOpen
        let stretch: CGFloat = event == nil ? 0 : 1
        let depth = content.snapshot?.height ?? 0
        let target: NotchMotion.Position = expanded ? .init(1, depth) : .zero
        labels.setVisible(event != nil)
        for shape in [black, glass?.mask].compactMap({ $0 }) {
            shape.body.bounds.size = placement.bodySize(at: target, stretch: stretch)
            shape.body.cornerRadius = expanded ? NotchPeek.radius : (event == nil ? 8 : placement.wings.radius)
            for (i, shoulder) in shape.shoulders.enumerated() {
                shoulder.transform = placement.shoulder(at: target.first, side: i, stretch: stretch)
            }
        }
        let open = content.look != nil && (expanded || event != nil)
        backdrop.opacity = open ? 0 : 1
        glass?.surround.opacity = open ? 1 : 0
        // A fixed camera stays behind the fading platform in Reduce Motion.
        platform.layer?.opacity = content.reduceMotion && !content.isOpen && event == nil ? 0 : 1
        rows.layer?.opacity = expanded ? 1 : 0
        rows.layer?.transform = transform(expanded ? 1 : 0, placement)
    }

    /// Prepare both hidden lines during the existing 100 ms display warmup.
    /// The presenter still checks the job and screen before revealing them.
    func prepareEvent(_ next: NotchEvent) {
        guard event == nil, motion == nil, !rootView.content.isOpen else { return }
        prepareGlass(for: next)
        labels.show(next, look: rootView.content.look, reduced: rootView.content.reduceMotion, crossfade: false, speed: 1)
    }

    func replaceEvent(_ next: NotchEvent, speed: Double) {
        if let id = event?.agentID, next.agentID != nil, next.agentID != id { rootView.content.moved = .now }
        event = next
        labels.show(next, look: rootView.content.look, reduced: rootView.content.reduceMotion, crossfade: true, speed: speed)
    }

    func animate(speed: Double, event next: NotchEvent? = nil, completion: @escaping @MainActor () -> Void) {
        let content = rootView.content
        guard var placement = shape, let base = platform.layer, let face = rows.layer else {
            completion()
            return
        }
        let range = frameRate
        let rate = Int(range.maximum)
        let pose = presented
        var from = pose.position
        let wasEvent = event != nil
        let exiting = wasEvent && next == nil && !content.isOpen
        let elapsed = max(0, (CACurrentMediaTime() - started) * speed)
        let wingVelocity = motion?.wingVelocity(at: elapsed) ?? 0
        event = next
        if let next { labels.show(next, look: content.look, reduced: content.reduceMotion, crossfade: false, speed: speed) }
        var velocity = motion?.velocity(at: elapsed) ?? .zero
        if content.isOpen, let next = content.placement?.opened(for: content.snapshot?.layout), next != placement {
            // The same body width, measured against the new open width.
            let ratio = placement.bodyExpansion / next.bodyExpansion
            from.first *= ratio
            velocity.first *= ratio
            placement = next
            shape = next
        }
        func shown(_ layer: CALayer) -> Float { (layer.animationKeys()?.isEmpty == false ? layer.presentation() : nil)?.opacity ?? layer.opacity }
        let opens = content.look != nil && (content.isOpen || next != nil)
        // Without glass so far, only the black shape was there.
        let melted = glass == nil ? 1 : shown(backdrop)
        let alpha = base.animation(forKey: "fade") == nil ? base.opacity : (base.presentation()?.opacity ?? base.opacity)
        generation &+= 1
        let token = generation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearAnimations()
        if opens { showGlass(placement, covering: !content.reduceMotion) }
        glass?.masked = !content.reduceMotion
        // For a reduced-motion close, fade the last visible geometry in
        // place above the fixed camera, then restore compact geometry.
        let fadingOut = content.reduceMotion && next == nil && !content.isOpen
        if fadingOut { base.opacity = 0 } else { installTarget(placement) }
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.generation == token else { return }
            self.motion = nil
            if fadingOut { self.synchronize() }
            else if !opens { self.removeGlass() }
            completion()
        }
        defer { CATransaction.commit() }
        if content.reduceMotion {
            motion = nil
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = wasEvent && content.isOpen ? 0 : alpha
            fade.toValue = base.opacity
            fade.duration = NotchMotion.fadeDuration / speed
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fade.preferredFrameRateRange = range
            base.add(fade, forKey: "fade")
            return
        }

        let target: NotchMotion.Position = content.isOpen ? .init(1, content.snapshot?.height ?? 0) : .zero
        let plan = NotchMotion(from: from, to: target, velocity: velocity,
                               fromWings: pose.stretch, toWings: next == nil ? 0 : 1, wingVelocity: wingVelocity)
        motion = plan
        // The same time samples drive the shape, opacity and scale.
        // Linear interpolation between them also works at variable refresh.
        let count = Int(ceil(plan.duration * Double(max(120, rate))))
        let delay = exiting ? 0.12 : 0
        let interval = plan.duration / Double(count)
        let lead = Int((delay / interval).rounded())
        let times = (-lead...count).map { max(0, Double($0) * interval) }
        let positions = times.map { plan.value(at: $0) }
        let wings = next != nil || pose.stretch > 0
        let expansion = wings ? times.map { plan.wings(at: $0) } : []
        let reveal = positions.map { NotchMotion.reveal(at: $0.first) }
        func animation(_ key: String, _ values: [Any]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = values
            a.duration = (plan.duration + delay) / speed
            a.preferredFrameRateRange = range
            return a
        }
        started = CACurrentMediaTime() + delay / speed
        let sizes = positions.indices.map { index in
            NSValue(size: placement.bodySize(at: positions[index], stretch: wings ? expansion[index] : 0))
        }
        if wasEvent || next != nil {
            labels.animate(entering: next != nil, speed: speed, rate: range,
                           crop: animation("bounds.size", sizes), target: body.bounds)
        }
        let shapes = [black, glass?.mask].compactMap { $0 }
        for shape in shapes { shape.body.add(animation("bounds.size", sizes), forKey: "size") }
        let radii = positions.indices.map { index -> CGFloat in
            let extra = wings ? (placement.wings.radius - 8) * expansion[index] : 0
            return 8 + (NotchPeek.radius - 8) * positions[index].first + extra
        }
        for shape in shapes { shape.body.add(animation("cornerRadius", radii), forKey: "radius") }
        for i in shoulders.indices {
            let transforms = positions.indices.map { index in
                NSValue(caTransform3D: placement.shoulder(at: positions[index].first, side: i,
                                                    stretch: wings ? expansion[index] : 0))
            }
            for shape in shapes { shape.shoulders[i].add(animation("transform", transforms), forKey: "shoulder") }
        }
        if let glass {
            // The black melts in the second half of the opening and is back
            // before the closing shape has gone far.
            func fade(_ from: Float, _ to: Float, after start: Double, for length: Double) -> CAKeyframeAnimation {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [from, from, to, to]
                fade.keyTimes = [0, start, start + length, plan.duration].map { NSNumber(value: $0 / plan.duration) }
                fade.timingFunctions = [.linear, .easeInEaseOut, .linear].map { CAMediaTimingFunction(name: $0) }
                fade.duration = plan.duration / speed
                fade.preferredFrameRateRange = range
                return fade
            }
            let left = Double(max(0, 1 - max(from.first, pose.stretch)))
            backdrop.add(opens ? fade(melted, 0, after: 0.11 * left, for: 0.25) : fade(melted, 1, after: 0, for: 0.1), forKey: "melt")
            // Closing drops the shadow at once. Any trace of it would show the
            // still glass around the shrinking shape.
            if opens { glass.surround.add(fade(0, 1, after: plan.duration - 0.2, for: 0.2), forKey: "shadow") }
        }

        // Stop the content animation as soon as the rows are
        // fully revealed or hidden. Only the inexpensive silhouette settles.
        let finalReveal: CGFloat = content.isOpen ? 1 : 0
        let last = reveal.lastIndex(where: { $0 != finalReveal })
        if last == nil && !content.isOpen { return }
        let visible = Array(reveal.prefix(last.map { $0 + 2 } ?? reveal.count))
        // Only the rows need clipping, and only until they fit. Unlike a
        // full-window mask, this leaves the moving background unfiltered.
        let clip = cropLayer
        clip.anchorPoint = CGPoint(x: 0.5, y: 1)
        clip.position = body.position
        clip.backgroundColor = NSColor.black.cgColor
        clip.maskedCorners = body.maskedCorners
        clip.cornerRadius = NotchPeek.radius
        clip.bounds = body.bounds
        face.mask = clip
        let crop = animation("bounds.size", Array(sizes.prefix(visible.count)))
        crop.duration *= Double(visible.count - 1) / Double(count)
        clip.add(crop, forKey: "crop")
        // Content-only size changes do not replay the reveal.
        guard last != nil else { return }
        let group = CAAnimationGroup()
        group.duration = crop.duration
        group.preferredFrameRateRange = range
        let effects: [CAAnimation] = [
            animation("opacity", visible),
            animation("transform", visible.map { NSValue(caTransform3D: transform($0, placement)) })
        ]
        for effect in effects { effect.duration = group.duration }
        group.animations = effects
        face.add(group, forKey: "reveal")
    }

    func finishReveal() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        labels.finishReveal()
        rows.layer?.mask = nil
        // Closed, there may already be new glass, waiting unseen for the
        // next opening.
        if let glass, let shape, rootView.content.isOpen || event != nil {
            glass.masked = false
            showGlass(shape)
        }
        CATransaction.commit()
    }

    func containsSurface(_ point: CGPoint) -> Bool {
        guard let window else { return false }
        let local = CGPoint(x: point.x - window.frame.minX, y: window.frame.maxY - point.y)
        return presentedPath?.contains(local) == true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let window, !window.ignoresMouseEvents else { return nil }
        let local = convert(point, from: superview)
        let screenPoint = window.convertPoint(toScreen: convert(local, to: nil))
        guard containsSurface(screenPoint) else { return nil }
        guard event == nil else { return self }
        // AppKit already has the destination layout while the controls are
        // still transparent. Until visible, the surface only opens details.
        if let layer = rows.layer, layer.animation(forKey: "reveal") != nil,
           (layer.presentation()?.opacity ?? 0) < 0.5 { return self }
        if let layer = platform.layer, layer.animation(forKey: "fade") != nil,
           (layer.presentation()?.opacity ?? 0) < 0.5 { return self }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func overPill(_ point: CGPoint) -> Bool {
        guard let window, let event, let rect = labels.pillRect(for: event) else { return false }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        return rect.contains(local) && containsSurface(point)
    }

    /// The whole card opens its agent or its job, so its text is a click target as well.
    /// Beside the camera, resting still brings up the list.
    func overCard(_ point: CGPoint) -> Bool {
        guard let event, (event.agentID != nil && event.pill != nil) || openJob != nil,
              let placement = rootView.content.placement, point.y < placement.frame.minY else { return false }
        return containsSurface(point)
    }

    private func pressPill() {
        guard let event else { return }
        if event.kind == .ring { onStopRing?() }
        else if event.agentID != nil { onOpenAgent?(event) }
        else if event.hasLog, let onViewLog { onViewLog() }
        else if let openJob { onOpenJob?(openJob) }
        else { rootView.onPress() }
    }

    override func mouseDown(with event: NSEvent) {
        if self.event == nil, rootView.content.isOpen { rootView.onPress(); return }
        guard self.event != nil, let window else { super.mouseDown(with: event); return }
        if self.event?.kind == .ring, event.clickCount > 1 { return }
        if (self.event?.agentID != nil && self.event?.pill != nil) ||
            overPill(window.convertPoint(toScreen: event.locationInWindow)) { pressPill() }
        else if let openJob { onOpenJob?(openJob) }
        else { rootView.onPress() }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointer?(window?.convertPoint(toScreen: event.locationInWindow))
    }

    #if DEBUG
    /// The black shape above the glass, once settled.
    var blackness: Float { backdrop.opacity }
    var animationRate: Float? { body.animation(forKey: "size")?.preferredFrameRateRange.preferred }
    private(set) var drawCount = 0
    private(set) var layoutCount = 0
    override func draw(_ rect: NSRect) { drawCount += 1; super.draw(rect) }
    override func updateLayer() { drawCount += 1; super.updateLayer() }
    override func layout() { layoutCount += 1; super.layout() }
    #endif
}
