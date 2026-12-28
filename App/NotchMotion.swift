import SwiftUI
import QuartzCore

/// A single spring controls both the horizontal expansion and extra height.
/// Evaluate it only when the target changes. Core Animation interpolates the
/// submitted keyframes while the main thread handles events and job updates.
struct NotchMotion {
    typealias Position = AnimatablePair<CGFloat, CGFloat>
    static let fadeDuration = 0.2
    let origin: Position
    let target: Position
    let velocity: Position
    let spring: Spring
    let duration: TimeInterval
    let fromWings: CGFloat
    let toWings: CGFloat
    let initialWingVelocity: CGFloat

    init(from: Position, to: Position, velocity: Position,
         fromWings: CGFloat = 0, toWings: CGFloat = 0, wingVelocity: CGFloat = 0) {
        self.fromWings = fromWings
        self.toWings = toWings
        self.initialWingVelocity = wingVelocity
        origin = from
        target = to
        self.velocity = velocity
        if toWings == 1 {
            spring = Spring(response: 0.45, dampingRatio: 0.78)
            duration = 0.68
            return
        }
        if fromWings > 0 && to == .zero {
            spring = Spring(response: 0.38, dampingRatio: 1)
            duration = 0.56
            return
        }
        let opening = to.first == 1
        spring = opening ? Spring(response: 0.42, dampingRatio: 0.80)
                         : Spring(response: 0.34, dampingRatio: 1)
        duration = opening ? 0.66 : 0.56
    }

    func wings(at time: TimeInterval) -> CGFloat {
        guard time < duration else { return toWings }
        return max(0, fromWings + spring.value(target: toWings - fromWings,
                                              initialVelocity: initialWingVelocity, time: max(0, time)))
    }

    func wingVelocity(at time: TimeInterval) -> CGFloat {
        guard time < duration else { return 0 }
        return spring.velocity(target: toWings - fromWings, initialVelocity: initialWingVelocity, time: max(0, time))
    }

    func value(at time: TimeInterval) -> Position {
        if time >= duration { return target }
        return origin + spring.value(target: target - origin, initialVelocity: velocity, time: time)
    }

    func velocity(at time: TimeInterval) -> Position {
        guard time < duration else { return .zero }
        return spring.velocity(target: target - origin, initialVelocity: velocity, time: max(0, time))
    }

    static func reveal(at progress: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - 0.78) / 0.22))
        return t * t * (3 - 2 * t)
    }
}

extension NotchPlacement {
    var wings: NotchWings { NotchWings() }

    func outline(at position: NotchMotion.Position, stretch: CGFloat = 0) -> NotchOutline {
        NotchOutline(camera: frame.size, offset: frame.midX - windowFrame.midX,
                     platformWidth: platformWidth, progress: position.first, depth: position.second,
                     wings: wings, stretch: stretch)
    }

    func path(at position: NotchMotion.Position, stretch: CGFloat = 0) -> CGPath {
        outline(at: position, stretch: stretch).path(in: CGRect(origin: .zero, size: windowFrame.size)).cgPath
    }

    var bodyExpansion: CGFloat { platformWidth - 24 - frame.width }

    func bodySize(at position: NotchMotion.Position, stretch: CGFloat = 0) -> CGSize {
        CGSize(width: frame.width + bodyExpansion * position.first + wings.bodyExpansion * stretch,
               height: frame.height + max(0, position.second + wings.depth * stretch))
    }

    func shoulder(at progress: CGFloat, side: Int, stretch: CGFloat = 0) -> CATransform3D {
        let scale = max(0.000001, progress + stretch * wings.shoulder / 12)
        var t = CATransform3DMakeScale(scale, scale, 1)
        t.m41 = (side == 0 ? -0.5 : 0.5) * (bodyExpansion * progress + wings.bodyExpansion * stretch)
        return t
    }

    func position(of size: CGSize) -> NotchMotion.Position {
        .init((size.width - frame.width) / bodyExpansion, size.height - frame.height)
    }
}

/// The spring interpolates horizontal expansion and extra depth in the same
/// transaction. The latter can also retarget while the list is already open.
struct NotchOutline: Shape, Equatable {
    let camera: CGSize
    let offset: CGFloat
    let platformWidth: CGFloat
    var progress: CGFloat
    var depth: CGFloat
    var wings = NotchWings()
    var stretch: CGFloat = 0

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, depth) }
        set { progress = newValue.first; depth = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let t = progress < 0.0001 ? 0 : progress
        let width = min(rect.width, camera.width + (platformWidth - camera.width) * t + wings.width * stretch)
        let height = min(rect.height, camera.height + max(0, depth + wings.depth * stretch))
        let left = rect.midX + offset - width / 2
        let right = left + width
        let top = rect.minY
        let bottom = top + height
        let shoulder = 12 * t + wings.shoulder * stretch
        let radius = min(8 + (NotchPeek.radius - 8) * t + (wings.radius - 8) * stretch, height - shoulder)
        let x = left + shoulder, end = right - shoulder
        var p = Path()
        p.move(to: CGPoint(x: left, y: top))
        p.addQuadCurve(to: CGPoint(x: x, y: top + shoulder), control: CGPoint(x: x, y: top))
        p.addLine(to: CGPoint(x: x, y: bottom - radius))
        p.addCurve(to: CGPoint(x: x + radius, y: bottom),
                   control1: CGPoint(x: x, y: bottom - 0.44771525 * radius),
                   control2: CGPoint(x: x + 0.44771525 * radius, y: bottom))
        p.addLine(to: CGPoint(x: end - radius, y: bottom))
        p.addCurve(to: CGPoint(x: end, y: bottom - radius),
                   control1: CGPoint(x: end - 0.44771525 * radius, y: bottom),
                   control2: CGPoint(x: end, y: bottom - 0.44771525 * radius))
        p.addLine(to: CGPoint(x: end, y: top + shoulder))
        p.addQuadCurve(to: CGPoint(x: right, y: top), control: CGPoint(x: end, y: top))
        p.closeSubpath()
        return p
    }
}
