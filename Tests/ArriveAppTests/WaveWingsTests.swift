import AppKit
import Testing
@testable import Arrive

@MainActor struct WaveWingsTests {
    private func camera() throws -> NotchPlacement {
        _ = NSApplication.shared
        return try #require(NotchPlacement(
            display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
            left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
            right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    @Test func wingsStayInTheStripAndNeverInterceptClicks() throws {
        let placement = try camera()
        let wings = WaveWings(orderFront: false)
        wings.show(placement: placement, source: .appleMusic, paused: false, reduceMotion: false)
        defer { wings.hide(animated: false) }
        let panel = wings.panel
        #expect(panel.ignoresMouseEvents && !panel.canBecomeKey && !panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.level == .statusBar)
        let frame = wings.body.frame.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
        #expect(frame == placement.frame.insetBy(dx: -34, dy: 0))
        #expect(wings.bars.count == 5)
        for (index, bar) in wings.bars.enumerated() {
            #expect(bar.position.x == frame.width - 17 + CGFloat(index - 2) * 4.5)
            #expect(bar.position.y == 16 && bar.bounds.width == 2.5 && bar.cornerRadius == 1.25)
        }
        let arrival = try #require(wings.body.animation(forKey: "bounds"))
        let maximum = panel.screen?.maximumFramesPerSecond ?? 0
        #expect(arrival.preferredFrameRateRange.preferred == Float(maximum > 0 ? maximum : 60))
        wings.hide(animated: true)
        #expect(wings.body.bounds.width == placement.frame.width)
        wings.show(placement: placement, source: .appleMusic, paused: false, reduceMotion: true)
        #expect(wings.body.animation(forKey: "bounds") == nil)
        #expect(wings.body.frame.width == frame.width)
    }

    @Test func silenceFallbackPauseAndReducedMotionAreDistinct() throws {
        let placement = try camera()
        let wings = WaveWings(orderFront: false)
        defer { wings.hide(animated: false) }
        func heights() -> [CGFloat] { wings.bars.map { $0.bounds.height } }
        wings.show(placement: placement, source: .spotify, paused: false, reduceMotion: false)
        let still = heights()
        #expect(Set(still).count > 1)
        wings.levels(nil)
        #expect(heights() == still)
        wings.levels([0, 0, 0, 0, 0])
        #expect(heights() == [3, 3, 3, 3, 3])
        let fall = try #require(wings.bars[0].animation(forKey: "bounds")).duration
        wings.levels([1, 0, 0.5, -1, .nan])
        #expect(heights() == [17, 3, 10, 3, 3])
        let rise = try #require(wings.bars[0].animation(forKey: "bounds")).duration
        #expect(rise < fall)
        wings.show(placement: placement, source: .spotify, paused: false, reduceMotion: false)
        #expect(heights() == [17, 3, 10, 3, 3])
        wings.levels(nil)
        #expect(heights() == [2.5, 2.5, 2.5, 2.5, 2.5])
        wings.show(placement: placement, source: .spotify, paused: true, reduceMotion: false)
        wings.levels([1, 1, 1, 1, 1])
        #expect(heights() == [2.5, 2.5, 2.5, 2.5, 2.5])
        wings.show(placement: placement, source: .spotify, paused: false, reduceMotion: true)
        wings.levels([1, 1, 1, 1, 1])
        #expect(heights() == [2.5, 2.5, 2.5, 2.5, 2.5])
        #expect(wings.bars.allSatisfy { $0.animationKeys()?.isEmpty != false })
    }

    @Test func eachSourceHasOnePalette() throws {
        for (source, outer, centre) in [(WaveSource.spotify, 0x30D158, 0x30D158),
                                        (.appleMusic, 0xFA2D48, 0xFA2D48),
                                        (.youtubeMusic, 0xF2F2F7, 0xFF3B30),
                                        (.youtube, 0xFF3B30, 0xF2F2F7),
                                        (.other, 0xBF5AF2, 0xBF5AF2)] {
            for index in 0..<5 {
                let rgb = try #require(source.color(at: index).components)
                let hex = rgb.prefix(3).reduce(0) { $0 * 256 + Int(($1 * 255).rounded()) }
                #expect(hex == (index == 2 ? centre : outer))
                #expect(rgb.last == 1)
            }
        }
    }

    @Test func coverAndBarsChangeTogether() throws {
        let placement = try camera()
        let wings = WaveWings(orderFront: false)
        defer { wings.hide(animated: false) }
        let sunset = try #require(SongCover(data: MadeUpCover.sunset)), video = try #require(SongCover(data: MadeUpCover.video))
        func shows(_ cover: SongCover?, _ source: WaveSource = .spotify) -> Bool {
            let colors = (0..<5).map { cover.map { MadeUpCover.rgb($0.color) } ?? source.color(at: $0) }
            let contents = wings.art.contents.map { $0 as! CGImage }
            return contents === cover?.image && wings.art.isHidden == (cover == nil) &&
                wings.icon.isHidden == (cover != nil) && wings.bars.map(\.backgroundColor) == colors
        }
        func fades() -> [CAAnimation?] {
            [wings.picture.animation(forKey: kCATransition)] + wings.bars.map { $0.animation(forKey: "backgroundColor") }
        }
        wings.setCover(sunset)
        wings.show(placement: placement, source: .spotify, paused: false, reduceMotion: false)
        #expect(shows(sunset) && fades().allSatisfy { $0 == nil })
        let art = wings.art
        #expect(art.frame == CGRect(x: 6, y: 5, width: 22, height: 22) && art.contentsGravity == .resizeAspectFill)
        #expect(art.cornerRadius == 5 && art.cornerCurve == .continuous && art.masksToBounds && art.borderWidth == 0.5)
        #expect(art.borderColor?.alpha == 0.22)

        wings.setCover(video)
        #expect(shows(video) && fades().allSatisfy { $0?.duration == 0.2 })
        wings.setCover(nil)
        #expect(shows(nil) && fades().allSatisfy { $0?.duration == 0.2 })
        // Another app takes over at once, even in the middle of a fade.
        wings.setCover(sunset)
        wings.setCover(nil)
        wings.show(placement: placement, source: .youtubeMusic, paused: false, reduceMotion: false)
        #expect(shows(nil, .youtubeMusic) && fades().allSatisfy { $0 == nil })
        wings.show(placement: placement, source: .youtubeMusic, paused: true, reduceMotion: true)
        wings.setCover(sunset)
        #expect(shows(sunset) && fades().allSatisfy { $0 == nil })
        wings.hide(animated: false)
        wings.setCover(nil)
        #expect(wings.art.contents == nil)
        wings.show(placement: placement, source: .youtubeMusic, paused: false, reduceMotion: false)
        #expect(shows(nil, .youtubeMusic) && fades().allSatisfy { $0 == nil })
    }

    #if DEBUG
    /// Only synthetic inputs and the fixture's own layers. Never capture the
    /// screen, the current track, any player metadata or sound.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_WAVE_SHOTS"] != nil))
    func waveFixtures() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["ARRIVE_WAVE_SHOTS"])
        try #require(path.hasPrefix("/"))
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let placement = try camera()
        let wings = WaveWings(orderFront: false)
        defer { wings.hide(animated: false) }
        let loud: [Float] = [0.94, 0.55, 1, 0.31, 0.68]
        let quiet: [Float] = [0.09, 0.2, 0.05, 0.31, 0.15]

        for source in WaveSource.allCases {
            wings.show(placement: placement, source: source, paused: false, reduceMotion: false)
            await wings.waitForIcon()
            for (name, levels) in [("loud", loud), ("quiet", quiet), ("silence", nil),
                                   ("still", nil), ("paused", nil)] as [(String, [Float]?)] {
                if name == "still" { wings.setPlayer(WavePlayer(source: source, pid: 1), heardSignal: false) }
                if name == "paused" {
                    wings.show(placement: placement, source: source, paused: true, reduceMotion: false)
                }
                wings.levels(levels)
                for dark in [false, true] {
                    let image = try snapshot(wings, dark: dark)
                    let file = "\(source.rawValue)-\(name)-\(dark ? "dark" : "light").png"
                    let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    try png.write(to: folder.appendingPathComponent(file), options: .withoutOverwriting)
                }
            }
        }
    }

    private func snapshot(_ wings: WaveWings, dark: Bool) throws -> CGImage {
        wings.panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let context = try #require(CGContext(data: nil, width: 640, height: 96, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        context.setFillColor(CGColor(gray: dark ? 0.17 : 0.93, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 48))
        context.translateBy(x: (320 - wings.body.bounds.width) / 2, y: 48 - wings.body.bounds.height)
        wings.body.render(in: context)
        return try #require(context.makeImage())
    }
    #endif
}
