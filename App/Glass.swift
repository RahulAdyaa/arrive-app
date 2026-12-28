import AppKit
import SwiftUI

/// Apple's Liquid Glass for the open views. The closed notch stays black.
/// Without glass (before macOS 26, or with Reduce Transparency) every view
/// keeps its solid look.
struct GlassLook: Equatable {
    /// Black in the dark look, white in the light one.
    static let tint = 0.4
    static let contrastTint = 0.6
    static let secondLine = 0.7
    /// Below the menu bar, the black strip melts into the glass over this.
    static let melt: CGFloat = 22

    let tint: Double

    static func pick(available: Bool, solid: Bool, contrast: Bool) -> GlassLook? {
        available && !solid ? GlassLook(tint: contrast ? contrastTint : tint) : nil
    }

    static var available: Bool { if #available(macOS 26, *) { true } else { false } }

    @MainActor static var system: GlassLook? {
        pick(available: available, solid: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
             contrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }
}

private struct GlassKey: EnvironmentKey { static let defaultValue: GlassLook? = nil }

extension EnvironmentValues {
    /// The glass below this view, or nil on a solid background.
    var glass: GlassLook? {
        get { self[GlassKey.self] }
        set { self[GlassKey.self] = newValue }
    }
}

extension ColorScheme {
    /// White on the notch and in a dark panel, black in a light one.
    func ink(_ opacity: Double) -> Color { (self == .dark ? Color.white : .black).opacity(opacity) }
}

/// The second line of a text. The system's own second level is too faint on
/// glass. Everywhere else this is exactly that level.
struct SecondLine: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.glass == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(environment.colorScheme.ink(GlassLook.secondLine))
    }
}

extension ShapeStyle where Self == SecondLine {
    static var second: SecondLine { SecondLine() }
}

extension View {
    /// `regular` glass in this shape, with the rim and shadow macOS gives it.
    @ViewBuilder func glass(_ look: GlassLook, in shape: some Shape, _ scheme: ColorScheme) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular.tint((scheme == .dark ? Color.black : .white).opacity(look.tint)), in: shape)
        } else { self }
    }
}

extension GlassLook? {
    /// A status colour as text: lighter on dark glass, darker on light glass.
    func text(_ color: Color, _ scheme: ColorScheme) -> Color {
        guard self != nil, let mixed = NSColor(color).blended(withFraction: 0.45, of: scheme == .dark ? .white : .black)
        else { return color }
        return Color(nsColor: mixed)
    }
}

/// A small coloured button. On glass, coloured text on a faint fill of the
/// same colour gets lost, so there the text is white on more colour.
struct TintedPill: ViewModifier {
    let tint: Color
    var fill = 0.16
    @Environment(\.glass) private var glass

    func body(content: Content) -> some View {
        content.foregroundStyle(glass == nil ? tint : .white)
            .background(tint.opacity(glass == nil ? fill : 0.4), in: Capsule())
    }
}

/// The open notch at its final size. Core Animation reveals it.
struct NotchGlassView: View {
    var look: GlassLook?
    var shape: NotchOutline?

    var body: some View {
        if let look, let shape {
            VStack(spacing: 0) {
                Color.black.frame(height: shape.camera.height)
                LinearGradient(stops: Self.melt, startPoint: .top, endPoint: .bottom).frame(height: GlassLook.melt)
                Spacer(minLength: 0)
            }
            .clipShape(shape)
            .glass(look, in: shape, .dark)
            .environment(\.colorScheme, .dark)
            .accessibilityHidden(true)
        }
    }

    /// An eased curve. A straight one shows as a line where it ends.
    static let melt: [Gradient.Stop] = (0...10).map {
        let x = Double($0) / 10
        return .init(color: .black.opacity(1 - x * x * (3 - 2 * x)), location: x)
    }
}

/// The notch's shape as layers that Core Animation can grow without drawing.
/// The GPU can interpolate bounds and a corner radius directly. Each
/// shoulder uses a single tiny, fixed path that translates and scales.
@MainActor
final class NotchSilhouette {
    let layer = CALayer()
    let body = CALayer()
    let shoulders = [CAShapeLayer(), CAShapeLayer()]

    init() {
        body.anchorPoint = CGPoint(x: 0.5, y: 1)
        body.backgroundColor = NSColor.black.cgColor
        body.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer.addSublayer(body)
        for (i, shoulder) in shoulders.enumerated() {
            // Overlap by one point to prevent a seam at fractional scales.
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 12))
            path.addQuadCurve(to: CGPoint(x: 12, y: 0), control: CGPoint(x: 12, y: 12))
            path.addLine(to: CGPoint(x: 13, y: 0))
            path.addLine(to: CGPoint(x: 13, y: 12))
            path.closeSubpath()
            var mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 13, ty: 0)
            shoulder.path = i == 0 ? path : path.copy(using: &mirror)
            shoulder.bounds = CGRect(x: 0, y: 0, width: 13, height: 12)
            shoulder.anchorPoint = CGPoint(x: i == 0 ? 12.0 / 13 : 1.0 / 13, y: 1)
            layer.addSublayer(shoulder)
        }
    }

    func layout(_ placement: NotchPlacement, in bounds: CGRect, scale: CGFloat) {
        layer.bounds = bounds
        layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        layer.contentsScale = scale
        body.position = CGPoint(x: placement.frame.midX - placement.windowFrame.minX, y: bounds.height)
        for (i, shoulder) in shoulders.enumerated() {
            let x = i == 0 ? placement.frame.minX : placement.frame.maxX
            shoulder.position = CGPoint(x: x - placement.windowFrame.minX, y: bounds.height)
            shoulder.contentsScale = scale
        }
    }

    func pose(_ position: NotchMotion.Position, _ placement: NotchPlacement) {
        body.bounds = CGRect(origin: .zero, size: placement.bodySize(at: position))
        body.cornerRadius = 8 + (NotchPeek.radius - 8) * position.first
        for (i, shoulder) in shoulders.enumerated() { shoulder.transform = placement.shoulder(at: position.first, side: i) }
    }

    /// Hands the whole spring to Core Animation, so nothing is drawn on the way.
    func move(_ plan: NotchMotion, _ placement: NotchPlacement, rate: CAFrameRateRange) {
        let count = Int(ceil(plan.duration * Double(max(120, rate.maximum))))
        let positions = (0...count).map { plan.value(at: Double($0) * plan.duration / Double(count)) }
        func add(_ key: String, _ values: [Any], to layer: CALayer) {
            let move = CAKeyframeAnimation(keyPath: key)
            move.values = values
            move.duration = plan.duration
            move.preferredFrameRateRange = rate
            layer.add(move, forKey: key)
        }
        add("bounds.size", positions.map { NSValue(size: placement.bodySize(at: $0)) }, to: body)
        add("cornerRadius", positions.map { 8 + (NotchPeek.radius - 8) * $0.first }, to: body)
        for (i, shoulder) in shoulders.enumerated() {
            add("transform", positions.map { NSValue(caTransform3D: placement.shoulder(at: $0.first, side: i)) }, to: shoulder)
        }
    }

    func clearAnimations() { for part in [body] + shoulders { part.removeAllAnimations() } }
}

/// Exists only while the notch is open or shows an event. The glass lies
/// still. Its mask moves with the black shape above it.
@MainActor
final class NotchGlass: NSView {
    private let hosting = NSHostingView(rootView: NotchGlassView())
    let mask = NotchSilhouette()
    /// Around the shape. It lets the glass's own shadow in at the end.
    let surround = CALayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        surround.backgroundColor = NSColor.black.cgColor
        mask.layer.addSublayer(surround)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var shape: NotchOutline? { hosting.rootView.shape }
    var look: GlassLook? { hosting.rootView.look }

    func show(_ look: GlassLook, _ shape: NotchOutline) {
        guard hosting.rootView.look != look || hosting.rootView.shape != shape else { return }
        hosting.rootView = NotchGlassView(look: look, shape: shape)
    }

    func layout(_ placement: NotchPlacement, in bounds: CGRect, scale: CGFloat) {
        if frame != bounds { frame = bounds; hosting.frame = bounds }
        mask.layout(placement, in: bounds, scale: scale)
        surround.frame = bounds
    }

    var masked: Bool {
        get { layer?.mask != nil }
        set { layer?.mask = newValue ? mask.layer : nil }
    }
}
