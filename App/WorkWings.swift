import AppKit
import ArriveIPC
import SwiftUI

/// What the closed notch and the menu bar say while agents work. Only rows
/// that are working count, so it ends by the tracker's own rules.
struct WorkSign: Equatable {
    /// Nil if different agents work.
    let provider: AgentProvider?
    let count: Int

    init(provider: AgentProvider?, count: Int) {
        self.provider = provider
        self.count = count
    }

    /// A request always comes first.
    init?(_ rows: [AgentRow]) {
        let working = rows.filter { $0.state == .working }
        guard let first = working.first, !rows.contains(where: { $0.state == .waiting }) else { return nil }
        self.init(provider: working.allSatisfy { $0.provider == first.provider } ? first.provider : nil, count: working.count)
    }

    var number: String? { count < 2 ? nil : count > 9 ? "9+" : String(count) }

    var label: String {
        guard count == 1, let provider else { return "\(count) agents are working" }
        return provider.displayName + " is working"
    }

    @MainActor func image(size: CGFloat, ring: CGFloat = 0) -> CGImage? {
        let renderer = ImageRenderer(content: WorkBadge(sign: self, size: size, ring: ring))
        renderer.scale = 2
        return renderer.cgImage
    }
}

/// The agent's badge, or how many work, in its colour or in grey.
private struct WorkBadge: View {
    let sign: WorkSign
    let size: CGFloat
    let ring: CGFloat

    var body: some View {
        let look = sign.provider?.info.badge
        let shape = RoundedRectangle(cornerRadius: size / 4)
        Group {
            if let number = sign.number {
                Text(number)
                    .font(.system(size: size * (number.count == 1 ? 0.72 : 0.56), weight: .bold, design: .rounded))
                    .foregroundStyle(look?.dark == true ? .black : .white)
                    .frame(width: size, height: size)
                    .background(look.map { Color(red: $0.red, green: $0.green, blue: $0.blue) } ?? Color(white: 0.36), in: shape)
            } else if let provider = sign.provider {
                AgentBadge(provider: provider, size: size)
            }
        }
        // Keeps a dark badge visible on the black notch.
        .overlay { shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5) }
        .padding(ring)
        .background(.black, in: RoundedRectangle(cornerRadius: size / 4 + ring))
    }
}

/// Takes the clicks of the wings, the first one too.
private final class WingFace: NSView {
    var press: () -> Void = {}
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { if event.clickCount == 1 { press() } }
}

/// A strip below the hover host, with a wing on each side of the camera. It
/// takes clicks only while it shows something. Otherwise the menu bar does.
/// The window only moves for a display change.
@MainActor
class SideWings {
    static let width: CGFloat = 34

    let panel = FloatingPanel(shadow: false)
    let body = CALayer()
    let ink = CALayer()
    let badge = CALayer()
    var onPress: (() -> Void)?
    private let orderFront: Bool
    private var camera = CGRect.zero
    private var closing: Task<Void, Never>?
    private(set) var rate = CAFrameRateRange.default

    init(orderFront: Bool = true) {
        self.orderFront = orderFront
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        let view = WingFace()
        view.press = { [weak self] in self?.onPress?() }
        view.wantsLayer = true
        panel.contentView = view
        view.layer?.addSublayer(body)
        body.backgroundColor = NSColor.black.cgColor
        body.cornerRadius = 8
        body.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        body.masksToBounds = true
        body.addSublayer(ink)
        ink.addSublayer(badge)
    }

    func isAt(_ placement: NotchPlacement) -> Bool { camera == placement.frame }

    func move(to placement: NotchPlacement) {
        camera = placement.frame
        let full = camera.insetBy(dx: -Self.width, dy: 0)
        panel.setFrame(full.integral, display: false)
        rate = .full(on: panel.screen)
        body.position = CGPoint(x: full.midX - panel.frame.minX, y: full.midY - panel.frame.minY)
        ink.frame = CGRect(origin: .zero, size: full.size)
    }

    func stayOpen() {
        closing?.cancel()
        closing = nil
    }

    func bringForward() { if orderFront { panel.orderFrontRegardless() } }

    var isClosing: Bool { closing != nil }

    func close(animated: Bool) {
        stayOpen()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        reveal(false, animated: animated)
        CATransaction.commit()
        guard animated else { panel.orderOut(nil); return }
        closing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            panel.orderOut(nil)
            closing = nil
        }
    }

    func reveal(_ expand: Bool, animated: Bool, reset: Bool = false) {
        panel.ignoresMouseEvents = !expand || onPress == nil
        // Inset the bounds origin along with the width so the artwork stays
        // centred in the wings even if a hover interrupts the arrival.
        let closed = ink.bounds.insetBy(dx: Self.width, dy: 0)
        let oldBounds = reset ? closed : body.presentation()?.bounds ?? body.bounds
        let oldAlpha = reset ? 0 : ink.presentation()?.opacity ?? ink.opacity
        body.removeAnimation(forKey: "bounds")
        ink.removeAnimation(forKey: "opacity")
        body.bounds = expand ? ink.bounds : closed
        ink.opacity = expand ? 1 : 0
        if animated {
            body.animate("bounds", from: oldBounds, to: body.bounds, duration: expand ? 0.26 : 0.19, rate: rate)
            ink.animate("opacity", from: oldAlpha, to: ink.opacity, duration: expand ? 0.22 : 0.1, rate: rate)
        }
    }
}

/// The sign without music: the badge left of the camera, three dots right.
@MainActor
final class WorkWings: SideWings {
    let dots = (0..<3).map { _ in CALayer() }
    private(set) var sign: WorkSign?
    private(set) var still = false

    override init(orderFront: Bool = true) {
        super.init(orderFront: orderFront)
        for dot in dots {
            dot.backgroundColor = CGColor(gray: 1, alpha: 1)
            dot.bounds.size = CGSize(width: 3.5, height: 3.5)
            dot.cornerRadius = 1.75
            ink.addSublayer(dot)
        }
    }

    func show(placement: NotchPlacement, sign next: WorkSign, still: Bool) {
        let entering = sign == nil, moved = !isAt(placement), changed = sign != next
        guard changed || moved || self.still != still else { return }
        let restart = entering || self.still != still
        stayOpen()
        sign = next
        self.still = still
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if moved {
            move(to: placement)
            badge.frame = CGRect(x: Self.width / 2 - 9, y: ink.bounds.midY - 9, width: 18, height: 18)
            for (index, dot) in dots.enumerated() {
                dot.position = CGPoint(x: ink.bounds.width - Self.width / 2 + CGFloat(index - 1) * 6.5, y: ink.bounds.midY)
            }
        }
        if changed { badge.contents = next.image(size: 18) }
        if entering || moved { reveal(true, animated: entering && !still, reset: moved) }
        if restart { pulse() }
        if entering { bringForward() }
    }

    /// Slow, and drawn by the window server alone at a low rate.
    private func pulse() {
        for (index, dot) in dots.enumerated() {
            dot.removeAnimation(forKey: "work")
            dot.opacity = still ? 0.8 : 0.35
            guard !still else { continue }
            let motion = CAKeyframeAnimation(keyPath: "opacity")
            motion.values = [0.35, 1, 0.35, 0.35]
            motion.keyTimes = [0, 0.2, 0.45, 1]
            motion.duration = 2
            motion.timeOffset = 2 - Double(index) * 0.3
            motion.repeatCount = .infinity
            motion.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
            dot.add(motion, forKey: "work")
        }
    }

    func hide(animated: Bool) {
        guard sign != nil || (isClosing && !animated) else { return }
        sign = nil
        dots.forEach { $0.removeAnimation(forKey: "work") }
        close(animated: animated && !still)
    }
}
