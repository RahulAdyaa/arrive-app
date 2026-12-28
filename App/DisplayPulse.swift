import AppKit
import QuartzCore

/// A link owns its target. Keep the target independent so releasing the
/// owner invalidates even a repeating link on an inactive display.
@MainActor
final class DisplayPulse {
    private final class Target: NSObject {
        var action: (() -> Void)?
        @objc func tick(_ link: CADisplayLink) { action?() }
    }

    private let target = Target()
    private var link: CADisplayLink?
    var running: Bool { link != nil }

    func start(on screen: NSScreen, atMaximumRate: Bool = false, action: (() -> Void)? = nil) {
        guard !running else { return }
        target.action = action
        let link = screen.displayLink(target: target, selector: #selector(Target.tick(_:)))
        if atMaximumRate, screen.maximumFramesPerSecond > 0 {
            let hz = Float(screen.maximumFramesPerSecond)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        }
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
        target.action = nil
    }

    deinit { link?.invalidate() }
}
