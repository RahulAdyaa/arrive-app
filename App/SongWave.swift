import SwiftUI

/// The bars in the open music view. Their heights live on layers, so a level
/// never reaches SwiftUI. Without levels they are five dots.
final class WaveBars: NSView, WaveLevels {
    static let size = CGSize(width: 25, height: 17)
    let bars = (0..<5).map { _ in CALayer() }
    private weak var relay: OpenWave?

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        for bar in bars {
            bar.cornerRadius = 1.5
            bar.bounds = CGRect(x: 0, y: 0, width: 3, height: 3)
            layer?.addSublayer(bar)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { Self.size }

    // Clicks belong to the view around the bars.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        still {
            for (index, bar) in bars.enumerated() {
                bar.position = CGPoint(x: bounds.midX + CGFloat(index - 2) * 5.5, y: bounds.midY)
            }
        }
    }

    func paint(_ colors: [CGColor]) {
        still { for (bar, color) in zip(bars, colors) { bar.backgroundColor = color } }
    }

    func levels(_ values: [Float]?) {
        let rate = CAFrameRateRange.full(on: window?.screen)
        still {
            for (index, bar) in bars.enumerated() {
                let level = values?.count == bars.count ? values![index] : 0
                bar.stretch(to: 3 + 14 * CGFloat(level.isFinite ? min(1, max(0, level)) : 0), rate: rate)
            }
        }
    }

    func listen(_ live: Bool, to next: OpenWave?) {
        if relay !== next { relay?.release(self) }
        relay = next
        if live { next?.claim(self) } else { next?.release(self) }
    }

    private func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// Which open view gets the levels: the settled hover or the clicked panel.
/// Never both, and only while its song plays.
@MainActor final class OpenWave {
    private(set) weak var bars: WaveBars?
    var onChange: (() -> Void)?
    private var telling = false

    func claim(_ next: WaveBars) {
        guard bars !== next else { return }
        bars = next
        tell()
    }

    func release(_ old: WaveBars) {
        guard bars === old else { return }
        bars = nil
        tell()
    }

    // SwiftUI is in the middle of an update here.
    private func tell() {
        guard !telling else { return }
        telling = true
        Task { [weak self] in
            self?.telling = false
            self?.onChange?()
        }
    }
}

struct SongWave: NSViewRepresentable {
    let player: SongPlayer
    let live: Bool
    let relay: OpenWave?

    func makeNSView(context: Context) -> WaveBars { WaveBars() }

    func updateNSView(_ view: WaveBars, context: Context) {
        let source = player.sound == nil ? player.song?.source.wave ?? .other : .other
        let light = context.environment.colorScheme == .light
        view.paint((0..<5).map { index in
            let color = player.cover.map { CGColor.rgb($0.color) } ?? source.color(at: index)
            return light ? color.readableOnWhite : color
        })
        view.listen(live && player.isPlaying && !player.held, to: relay)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WaveBars, context: Context) -> CGSize? { WaveBars.size }

    static func dismantleNSView(_ view: WaveBars, coordinator: ()) { view.listen(false, to: nil) }
}

extension CGColor {
    /// Darkened until it has 3:1 on white. The hue stays.
    var readableOnWhite: CGColor {
        guard let rgb = components, rgb.count == 4 else { return self }
        func contrast(_ scale: CGFloat) -> CGFloat {
            let light = rgb.prefix(3).map { raw -> CGFloat in
                let value = raw * scale
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 1.05 / (0.2126 * light[0] + 0.7152 * light[1] + 0.0722 * light[2] + 0.05)
        }
        guard let scale = stride(from: 1, through: 0, by: -0.005).first(where: { contrast($0) >= 3 }), scale < 1
        else { return self }
        return CGColor(srgbRed: rgb[0] * scale, green: rgb[1] * scale, blue: rgb[2] * scale, alpha: rgb[3])
    }
}

extension CAFrameRateRange {
    @MainActor static func full(on screen: NSScreen?) -> Self {
        let maximum = screen?.maximumFramesPerSecond ?? 0
        let hz = Float(maximum > 0 ? maximum : 60)
        return Self(minimum: hz, maximum: hz, preferred: hz)
    }
}

extension CALayer {
    /// A bar rises quickly and falls slowly.
    func stretch(to height: CGFloat, animated: Bool = true, rate: CAFrameRateRange) {
        if !animated { removeAnimation(forKey: "bounds") }
        guard height != bounds.height else { return }
        let old = presentation()?.bounds ?? bounds
        bounds.size.height = height
        if animated && old.height > 0 {
            animate("bounds", from: old, to: bounds, duration: height > old.height ? 0.055 : 0.18, rate: rate)
        }
    }

    func animate(_ key: String, from: Any, to: Any, duration: Double, rate: CAFrameRateRange) {
        let motion = CABasicAnimation(keyPath: key)
        motion.fromValue = from
        motion.toValue = to
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(name: .easeOut)
        motion.preferredFrameRateRange = rate
        add(motion, forKey: key)
    }
}
