import AppKit
import SwiftUI

/// Measurements shared by the drawn surface, the content and hit testing.
struct NotchWings: Equatable {
    let left: CGFloat = 56
    let right: CGFloat = 56
    let shoulder: CGFloat = 4
    let depth: CGFloat = 52
    let radius: CGFloat = 17
    let inset: CGFloat = 16
    let headlineInset: CGFloat = 10
    // Balance the outer margins without spending more space in the menu bar.
    let attentionInset: CGFloat = 13
    var width: CGFloat { left + right }
    var bodyExpansion: CGFloat { width - 2 * shoulder }

    func pillWidth(for event: NotchEvent) -> CGFloat {
        event.hasLog ? 68 : 52
    }
}

private final class WingMessage: ObservableObject {
    @Published var look: GlassLook?
    @Published var event: NotchEvent?
    var transitionID = 0
    var reduced = false
    var onPill: ((NotchEvent) -> Void)?
}

private struct StatusMark: View {
    let event: NotchEvent?

    var body: some View {
        ZStack {
            if let event, let value = event.progress, event.kind == .running {
                Circle().strokeBorder(event.color.opacity(0.26), lineWidth: 2.5)
                Circle().inset(by: 1.25).trim(from: 0, to: min(1, max(0, value)))
                    .stroke(event.color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                Circle().fill(event?.color ?? .clear)
                Image(systemName: event?.symbol ?? "checkmark")
                    .font(.system(size: 10, weight: .heavy))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(.black)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}

private struct EventBar: View {
    let event: NotchEvent?

    var body: some View {
        // Keep each segment a simple rounded layer. A Canvas requires
        // bringing up a separate renderer during the first presentation.
        GeometryReader { geometry in
            if let event {
                if let progress = event.progress, event.kind == .running {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(event.color)
                        .frame(width: geometry.size.width * min(1, max(0, progress)))
                } else {
                    let count = max(1, event.segments.count)
                    let gap = min(3, geometry.size.width / CGFloat(count * 2))
                    HStack(spacing: gap) {
                        ForEach(event.segments.indices, id: \.self) { index in
                            Capsule().fill(event.segments[index] ? Color.green : .white.opacity(0.24))
                        }
                    }
                }
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

private struct EventLine: View {
    @ObservedObject var message: WingMessage
    let top: Bool
    private let wings = NotchWings()

    var body: some View {
        // Mount the font, symbol and bar views behind the hidden faces at
        // panel setup so the first reveal only needs the message data.
        let event = message.event
        let needsYou = event?.kind == .agent
        let leading = needsYou ? CGFloat(3) : wings.headlineInset
        // The final glyph already has a one-point side bearing.
        let trailing = needsYou ? wings.attentionInset - 1 : wings.headlineInset
        Group {
            if top {
                HStack(spacing: 0) {
                    StatusMark(event: event)
                        .padding(.leading, needsYou ? wings.attentionInset : 0)
                        .frame(width: wings.left, alignment: needsYou ? .leading : .center)
                    Spacer(minLength: 0)
                    Text(verbatim: event?.text ?? " ")
                        .font(needsYou ? .system(size: 10, weight: .semibold).width(.condensed) :
                                .system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(event?.color ?? .clear)
                        .lineLimit(1).minimumScaleFactor(needsYou ? 0.78 : 0.84)
                        .frame(width: wings.right - leading - trailing, alignment: needsYou ? .trailing : .center)
                        .contentTransition(message.reduced ? .opacity : .numericText())
                        .padding(.leading, leading)
                        .padding(.trailing, trailing)
                }
            } else {
                VStack(spacing: 5) {
                    HStack(spacing: 10) {
                        if let provider = event?.provider { AgentBadge(provider: provider) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: event?.title ?? " ")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.95))
                                // File names matter at both ends, tasks at the start.
                                .truncationMode(event?.agentID == nil ? .middle : .tail)
                            Text(verbatim: event?.subtitle ?? " ")
                                .font(.system(size: 10.5))
                                .foregroundStyle(message.look == nil ? Color(nsColor: .secondaryLabelColor) : .white.opacity(GlassLook.secondLine))
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let event, let pill = event.pill {
                            Button { message.onPill?(event) } label: {
                                Text(pill).font(.system(size: 11, weight: .semibold))
                                    .frame(width: wings.pillWidth(for: event), height: 22)
                                    .modifier(EventPill(event: event))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(pill) for " + (event.provider.map { $0.displayName + ", " } ?? "") + event.title)
                        }
                    }
                    if event?.progress != nil || event?.segments.isEmpty != true {
                        EventBar(event: event)
                    }
                }
                .padding(.horizontal, wings.inset)
                .padding(.bottom, 4)
                .frame(maxHeight: .infinity)
                .id(message.transitionID)
                .transition(.opacity)
            }
        }
        .environment(\.glass, message.look)
        .environment(\.colorScheme, .dark)
    }
}

private struct EventPill: ViewModifier {
    let event: NotchEvent

    @ViewBuilder func body(content: Content) -> some View {
        if event.kind == .agent { content.foregroundStyle(.black).background(event.color, in: Capsule()) }
        else { content.modifier(TintedPill(tint: event.color, fill: 0.18)) }
    }
}

// The host routes event clicks against the animated path. Never intercept
// AppKit hits intended for the live rows underneath an invisible overlay.
private final class EventOverlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Two stable backing layers reveal independently beneath a shared crop.
/// SwiftUI only receives new data when a different message takes over.
@MainActor
final class WingContent {
    private let message = WingMessage()
    private let faces = [NSView(), NSView()]
    private let container = EventOverlay()
    private let clip = CALayer()
    var onPill: ((NotchEvent) -> Void)? {
        get { message.onPill }
        set { message.onPill = newValue }
    }

    init(in platform: NSView) {
        container.wantsLayer = true
        platform.addSubview(container)
        for (index, face) in faces.enumerated() {
            face.wantsLayer = true
            face.layer?.opacity = 0
            let label = NSHostingView(rootView: EventLine(message: message, top: index == 0))
            label.sizingOptions = []
            label.autoresizingMask = [.width, .height]
            face.addSubview(label)
            container.addSubview(face)
        }
        clip.anchorPoint = CGPoint(x: 0.5, y: 1)
        clip.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        clip.backgroundColor = NSColor.black.cgColor
        clip.cornerRadius = NotchWings().radius
    }

    func layout(_ placement: NotchPlacement) {
        let frame = placement.frame, window = placement.windowFrame
        let wings = placement.wings
        let width = frame.width + wings.width
        let x = frame.minX - window.minX - wings.left
        let y = window.height - frame.height
        container.frame = CGRect(origin: .zero, size: window.size)
        clip.position = CGPoint(x: frame.midX - window.minX, y: window.height)
        faces[0].frame = CGRect(x: x, y: y, width: width, height: frame.height)
        faces[1].frame = CGRect(x: x, y: y - wings.depth, width: width, height: wings.depth)
        for face in faces { face.subviews.first?.frame = face.bounds }
    }

    func pillRect(for event: NotchEvent) -> CGRect? {
        guard event.pill != nil else { return nil }
        let row = faces[1].frame
        let wings = NotchWings()
        let width = wings.pillWidth(for: event)
        return CGRect(x: row.maxX - wings.inset - width, y: row.midY + 2 - 11, width: width, height: 22)
    }

    func show(_ event: NotchEvent, look: GlassLook?, reduced: Bool, crossfade: Bool, speed: Double) {
        if message.look != look { message.look = look }
        guard message.event != event || message.reduced != reduced else { return }
        message.reduced = reduced
        if crossfade { message.transitionID &+= 1 }
        withAnimation(crossfade ? .easeInOut(duration: 0.2 / speed) : nil) {
            message.event = event
        }
    }

    private var visible: Bool?
    func setVisible(_ visible: Bool) {
        // Ordinary hover transitions need no event-layer or AX mutations.
        guard self.visible != visible || container.layer?.mask != nil else { return }
        self.visible = visible
        finishReveal()
        container.setAccessibilityHidden(!visible)
        for face in faces {
            face.layer?.removeAnimation(forKey: "wing")
            face.layer?.opacity = visible ? 1 : 0
        }
    }

    func finishReveal() {
        guard container.layer?.mask != nil else { return }
        clip.removeAllAnimations()
        container.layer?.mask = nil
    }

    func animate(entering: Bool, speed: Double, rate: CAFrameRateRange,
                 crop: CAKeyframeAnimation, target: CGRect) {
        // Keep the crop on exit too. A hover can interrupt the initial
        // reveal before the surface has grown enough to fit either line.
        clip.bounds = target
        container.layer?.mask = clip
        clip.add(crop, forKey: "crop")
        for (index, face) in faces.enumerated() {
            guard let layer = face.layer else { continue }
            let duration = entering ? 0.19 : 0.12
            let start = entering ? (index == 0 ? 0.09 : 0.13) : 0
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = entering ? 0 : (layer.presentation()?.opacity ?? 1)
            opacity.toValue = entering ? 1 : 0
            var effects: [CAAnimation] = [opacity]
            if entering {
                let slide = CABasicAnimation(keyPath: "transform")
                var initial = CATransform3DMakeScale(index == 0 ? 0.94 : 0.98, 0.94, 1)
                initial.m42 = index == 0 ? 0 : 4
                slide.fromValue = NSValue(caTransform3D: initial)
                slide.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                effects.append(slide)
            }
            let group = CAAnimationGroup()
            group.duration = (start + duration) / speed
            group.preferredFrameRateRange = rate
            for effect in effects {
                effect.duration = duration / speed
                effect.beginTime = start / speed
                effect.fillMode = .backwards
                effect.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            }
            group.animations = effects
            layer.add(group, forKey: "wing")
        }
    }
}
