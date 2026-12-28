import AppKit

enum WaveSource: String, CaseIterable, Sendable {
    case appleMusic, spotify, youtubeMusic, youtube, other

    private var style: (bundleID: String, bars: Int, centre: Int?) {
        switch self {
        case .appleMusic:   (MusicSource.appleMusic.bundleID, 0xFA2D48, nil)
        case .spotify:      (MusicSource.spotify.bundleID, 0x30D158, nil)
        case .youtubeMusic: ("com.google.Chrome", 0xF2F2F7, 0xFF3B30)
        case .youtube:      ("com.google.Chrome", 0xFF3B30, 0xF2F2F7)
        case .other:        ("", 0xBF5AF2, nil)
        }
    }

    var bundleID: String { style.bundleID }

    func color(at index: Int) -> CGColor {
        .rgb(index == 2 ? style.centre ?? style.bars : style.bars)
    }
}

extension CGColor {
    static func rgb(_ value: Int) -> CGColor {
        CGColor(srgbRed: CGFloat(value >> 16) / 255,
                green: CGFloat((value >> 8) & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}

/// A click-through surface below the hover host. The window only moves for a
/// display change. Core Animation clips the reveal and interpolates each band.
@MainActor
final class WaveWings {
    private static let width: CGFloat = 34
    private static let still: [Float] = [0.24, 0.60, 0.96, 0.44, 0.18]

    let panel = FloatingPanel(shadow: false)
    let body = CALayer()
    let bars = (0..<5).map { _ in CALayer() }
    private let ink = CALayer()
    let picture = CALayer()
    let icon = CALayer()
    let art = CALayer()
    private let orderFront: Bool
    private var source: WaveSource?
    private var sound: SoundApp?
    private var player: WavePlayer?
    private var heardSignal = false
    private var cover: SongCover?

    // Hiding for hover or an alert does not end the source. Changing
    // player (including a relaunched process) starts with fresh evidence.
    func setPlayer(_ next: WavePlayer?, heardSignal: Bool) {
        let previous = self.heardSignal
        self.heardSignal = heardSignal || (next == player && previous)
        player = next
        // Reduce Motion has no live frame subscription.
        if reduced && previous != self.heardSignal { levels(nil) }
    }

    private var paused = false
    private var reduced = false
    private var camera = CGRect.zero
    private var closing: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var rate = CAFrameRateRange.default

    init(orderFront: Bool = true) {
        self.orderFront = orderFront
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        let view = NSView()
        view.wantsLayer = true
        panel.contentView = view
        view.layer?.addSublayer(body)
        body.backgroundColor = NSColor.black.cgColor
        body.cornerRadius = 8
        body.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        body.masksToBounds = true
        body.addSublayer(ink)
        ink.addSublayer(picture)
        picture.addSublayer(icon)
        picture.addSublayer(art)
        icon.contentsGravity = .resizeAspect
        art.isHidden = true
        art.contentsGravity = .resizeAspectFill
        art.masksToBounds = true
        art.cornerRadius = 5
        art.cornerCurve = .continuous
        // Keeps a black cover visible on the black notch.
        art.borderWidth = 0.5
        art.borderColor = CGColor(gray: 1, alpha: 0.22)
        for bar in bars {
            bar.cornerRadius = 1.25
            bar.bounds.size.width = 2.5
            ink.addSublayer(bar)
        }
    }

    /// The cover and the bars fade together. Without a cover, both go back
    /// to the player's own icon and colours.
    func setCover(_ next: SongCover?) {
        guard next != cover else { return }
        cover = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paint(fade: source != nil && !reduced)
        CATransaction.commit()
    }

    private func paint(fade: Bool) {
        if fade {
            let motion = CATransition()
            motion.type = .fade
            motion.duration = 0.2
            motion.preferredFrameRateRange = rate
            picture.add(motion, forKey: kCATransition)
        } else {
            picture.removeAnimation(forKey: kCATransition)
        }
        art.contents = cover?.image
        art.isHidden = cover == nil
        icon.isHidden = cover != nil
        for (index, bar) in bars.enumerated() {
            guard let color = cover.map({ CGColor.rgb($0.color) }) ?? source?.color(at: index) else { continue }
            let old = bar.presentation()?.backgroundColor ?? bar.backgroundColor
            bar.removeAnimation(forKey: "backgroundColor")
            bar.backgroundColor = color
            if fade, let old { bar.animate("backgroundColor", from: old, to: color, duration: 0.2, rate: rate) }
        }
    }

    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool) {
        let entering = self.source == nil
        let moved = camera != placement.frame
        let changed = self.source != source || sound != player?.sound
        sound = player?.sound
        guard changed || moved || self.paused != paused || reduced != reduceMotion else { return }
        closing?.cancel()
        closing = nil
        self.source = source
        self.paused = paused
        reduced = reduceMotion

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if moved {
            camera = placement.frame
            let full = camera.insetBy(dx: -Self.width, dy: 0)
            panel.setFrame(full.integral, display: false)
            rate = .full(on: panel.screen)
            body.position = CGPoint(x: full.midX - panel.frame.minX, y: full.midY - panel.frame.minY)
            ink.frame = CGRect(origin: .zero, size: full.size)
            picture.frame = CGRect(x: 0, y: 0, width: Self.width, height: full.height)
            icon.frame = CGRect(x: Self.width / 2 - 9.5, y: ink.bounds.midY - 9.5, width: 19, height: 19)
            art.frame = CGRect(x: Self.width / 2 - 11, y: ink.bounds.midY - 11, width: 22, height: 22)
            for (index, bar) in bars.enumerated() {
                bar.position = CGPoint(x: full.width - Self.width / 2 + CGFloat(index - 2) * 4.5,
                                       y: ink.bounds.midY)
            }
        }
        if changed {
            paint(fade: false)
            loadIcon(source)
        }
        if entering || moved || reduced {
            reveal(true, animated: entering && !reduced, reset: moved)
        }
        levels(nil)
        if entering && orderFront { panel.orderFrontRegardless() }
    }

    private func loadIcon(_ source: WaveSource) {
        loading?.cancel()
        icon.contents = nil
        loading = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let image: NSImage?
            if let sound = self?.sound {
                image = await sound.icon()
            } else if source == .other {
                image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [.white]))
            } else {
                image = await MusicPlayerIcon.prepare(bundleID: source.bundleID)
                    ?? NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
                        .withSymbolConfiguration(.init(paletteColors: [.white]))
            }
            guard let self, !Task.isCancelled, self.source == source else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            icon.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            CATransaction.commit()
        }
    }

    /// The tall fallback is only for a source with no signal yet. A real
    /// sample can round to five zero heights and still counts as signal.
    func levels(_ values: [Float]?) {
        guard source != nil else { return }
        if values?.count == bars.count { heardSignal = true }
        let dots = paused || (heardSignal && (values == nil || reduced))
        var sample = values ?? Self.still
        if reduced || sample.count != bars.count { sample = Self.still }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (index, bar) in bars.enumerated() {
            let level = sample[index].isFinite ? min(1, max(0, sample[index])) : 0
            bar.stretch(to: dots ? 2.5 : 3 + 14 * CGFloat(level), animated: !reduced, rate: rate)
        }
    }

    func hide(animated: Bool) {
        guard source != nil || (closing != nil && !animated) else { return }
        source = nil
        sound = nil
        loading?.cancel()
        closing?.cancel()
        closing = nil
        let collapse = animated && !reduced
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        reveal(false, animated: collapse)
        CATransaction.commit()
        guard collapse else { panel.orderOut(nil); return }
        closing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            panel.orderOut(nil)
            closing = nil
        }
    }

    private func reveal(_ expand: Bool, animated: Bool, reset: Bool = false) {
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

    #if DEBUG
    func waitForIcon() async { await loading?.value }
    #endif
}
