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

/// The music in the wings. Core Animation clips the reveal and interpolates
/// each band.
@MainActor
final class WaveWings: SideWings {
    private static let still: [Float] = [0.24, 0.60, 0.96, 0.44, 0.18]

    let bars = (0..<5).map { _ in CALayer() }
    let picture = CALayer()
    let icon = CALayer()
    let art = CALayer()
    private var work: WorkSign?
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
    private var loading: Task<Void, Never>?

    override init(orderFront: Bool = true) {
        super.init(orderFront: orderFront)
        ink.insertSublayer(picture, below: badge)
        badge.isHidden = true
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

    /// An agent at work, small on the corner of the cover. Nothing gets wider,
    /// and it doesn't move: the wave does already.
    func setWork(_ next: WorkSign?) {
        guard next != work else { return }
        work = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        badge.isHidden = next == nil
        badge.contents = next?.image(size: 13, ring: 1.5)
        CATransaction.commit()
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
        let moved = !isAt(placement)
        let changed = self.source != source || sound != player?.sound
        sound = player?.sound
        guard changed || moved || self.paused != paused || reduced != reduceMotion else { return }
        stayOpen()
        self.source = source
        self.paused = paused
        reduced = reduceMotion

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if moved {
            move(to: placement)
            let full = ink.bounds
            picture.frame = CGRect(x: 0, y: 0, width: Self.width, height: full.height)
            icon.frame = CGRect(x: Self.width / 2 - 9.5, y: ink.bounds.midY - 9.5, width: 19, height: 19)
            art.frame = CGRect(x: Self.width / 2 - 11, y: ink.bounds.midY - 11, width: 22, height: 22)
            badge.frame = CGRect(x: art.frame.maxX - 11, y: art.frame.minY - 4, width: 16, height: 16)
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
        if entering { bringForward() }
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
        guard source != nil || (isClosing && !animated) else { return }
        source = nil
        sound = nil
        loading?.cancel()
        close(animated: animated && !reduced)
    }

    #if DEBUG
    func waitForIcon() async { await loading?.value }
    #endif
}
