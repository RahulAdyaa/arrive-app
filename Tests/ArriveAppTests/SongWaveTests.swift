import AppKit
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class Notch: WaveSurface, WaveSampling {
    var starts = 0
    var stops = 0
    var visible = false
    var levels: [Float]?
    var send: (@MainActor ([Float]?) -> Void)?
    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) { starts += 1; send = deliver }
    func stop() { stops += 1; send = nil }
    func reset() {}
    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool) { visible = true }
    func levels(_ values: [Float]?) { levels = values }
    func hide(animated: Bool) { visible = false }
}

@MainActor struct SongWaveTests {
    private let notch = Notch()
    private let beat: [Float] = [0, 0.5, 1, 0.5, 0]
    private let song = MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window",
                                  isPlaying: true, canControl: true)

    private func placement() throws -> NotchPlacement {
        try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                    left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                    right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    private func heights(_ bars: WaveBars) -> [CGFloat] { bars.bars.map(\.bounds.height) }

    @Test func oneListenerMovesBetweenTheNotchAndTheOpenView() throws {
        let wave = MusicWave(surface: notch, sampler: notch)
        let hover = WaveBars(), panel = WaveBars()
        let camera = try placement()
        func apply(_ view: WaveBars?, covered: Bool = true, playing: Bool = true, reduced: Bool = false, power: Bool = false) {
            wave.update(player: WavePlayer(source: .spotify, pid: 404), playing: playing, placement: camera, covered: covered,
                        reduceMotion: reduced, lowPower: power, view: view)
        }
        apply(nil, covered: false)
        #expect(notch.visible && notch.starts == 1)
        // Opening: nothing listens until the view has settled.
        apply(nil)
        #expect(!notch.visible && notch.starts == 1 && notch.stops == 1)
        apply(hover)
        apply(hover)
        #expect(!notch.visible && notch.starts == 2)
        let late = try #require(notch.send)
        notch.levels = nil
        late(beat)
        #expect(heights(hover) == [3, 10, 17, 10, 3] && notch.levels == nil)
        apply(panel)
        #expect(notch.starts == 3 && notch.stops == 2 && heights(hover) == [3, 3, 3, 3, 3])
        late(beat)
        #expect(heights(hover) == [3, 3, 3, 3, 3] && heights(panel) == [3, 3, 3, 3, 3])
        notch.send?(beat)
        #expect(heights(panel)[2] == 17)
        // The open view follows the music in Low Power Mode too, drawn half as often.
        apply(panel, power: true)
        notch.send?(beat)
        notch.send?(beat)
        #expect(notch.starts == 3 && heights(panel)[2] == 17)
        // Paused and Reduce Motion: five dots and no listener, whatever the power mode.
        for (playing, reduced, power) in [(false, false, false), (true, true, false), (false, false, true), (true, true, true)] {
            apply(panel)
            notch.send?(beat)
            apply(panel, playing: playing, reduced: reduced, power: power)
            #expect(notch.send == nil && heights(panel) == [3, 3, 3, 3, 3])
        }
        apply(panel)
        apply(nil, covered: false)
        #expect(notch.visible && notch.send != nil)
        notch.send?(beat)
        #expect(notch.levels == beat && heights(panel) == [3, 3, 3, 3, 3])
        apply(panel)
        wave.disable()
        #expect(notch.send == nil && heights(panel) == [3, 3, 3, 3, 3])
    }

    @Test func aStalledListenerFallsBackToDots() async throws {
        let wave = MusicWave(surface: notch, sampler: notch)
        let bars = WaveBars()
        wave.update(player: WavePlayer(source: .spotify, pid: 404), playing: true, placement: try placement(), covered: true,
                    reduceMotion: false, lowPower: false, view: bars)
        notch.send?(beat)
        #expect(heights(bars)[2] == 17)
        for _ in 0..<50 where heights(bars)[2] != 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(heights(bars) == [3, 3, 3, 3, 3])
    }

    @Test func barsKeepTheirPlaces() {
        let bars = WaveBars()
        bars.frame = CGRect(x: 0, y: 0, width: 25, height: 17)
        bars.layout()
        #expect(bars.intrinsicContentSize == CGSize(width: 25, height: 17))
        #expect(bars.bars.map(\.frame.minX) == [0, 5.5, 11, 16.5, 22])
        bars.levels([2, .nan, -1, 1, 0.5])
        #expect(heights(bars) == [17, 3, 3, 17, 10] && bars.bars.allSatisfy { $0.position.y == 8.5 })
        bars.levels([1])
        #expect(heights(bars) == [3, 3, 3, 3, 3])
    }

    private func parts(_ color: CGColor) -> (hue: CGFloat, contrast: CGFloat) {
        let rgb = color.components!.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return (NSColor(cgColor: color)!.hueComponent, 1.05 / (0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2] + 0.05))
    }

    @Test func coloursAreDarkenedForALightPanelWithoutChangingHue() {
        for value in [0x30D158, 0xBF5AF2, 0xFA2D48, 0xF2F2F7, 0x20B8C8, 0xFFE000, 0xFFFFFF, 0x3A1140] {
            let color = CGColor.rgb(value), dark = color.readableOnWhite
            #expect(parts(dark).contrast >= 3)
            #expect(abs(parts(dark).hue - parts(color).hue) < 0.01)
            // As little as needed. A dark colour stays as it is.
            #expect(parts(color).contrast >= 3 ? dark == color : parts(dark).contrast < 3.1)
        }
    }

    @Test func onlyASettledPlayingViewListens() async throws {
        _ = NSApplication.shared
        let relay = OpenWave()
        var changes = 0
        relay.onChange = { changes += 1 }
        func view(_ live: Bool, _ player: SongPlayer) -> AnyView {
            AnyView(SongView(player: player, live: live, wave: relay) { _ in }.frame(width: 300, height: 114))
        }
        var playing = SongPlayer(song: song)
        playing.wave = true
        let host = NSHostingView(rootView: view(false, playing))
        let panel = FloatingPanel(shadow: false)
        panel.setContentSize(CGSize(width: 300, height: 114))
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -15_000, y: -15_000))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil); panel.contentView = nil }
        func settle(_ next: AnyView) async throws {
            host.rootView = next
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        try await settle(view(false, playing))
        #expect(relay.bars == nil && changes == 0)
        try await settle(view(true, playing))
        let bars = try #require(relay.bars)
        #expect(changes == 1)
        // Levels stay on their layers. SwiftUI has nothing to lay out or draw.
        bars.levels(beat)
        #expect(!host.needsLayout && !host.needsDisplay && heights(bars)[2] == 17)
        var other = playing
        other.song = MusicTrack(source: .spotify, title: song.title, artist: song.artist, isPlaying: false, canControl: true)
        try await settle(view(true, other))
        #expect(relay.bars == nil && changes == 2)
        other = playing
        other.held = true
        try await settle(view(true, other))
        #expect(relay.bars == nil)
        try await settle(view(true, playing))
        #expect(relay.bars != nil)
        // The switch is off: the title gets the space.
        other = playing
        other.wave = false
        try await settle(view(true, other))
        #expect(relay.bars == nil)
    }

    @Test func theHoverListensOnceSettledAndGivesTheWaveBack() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let suite = "ArriveSongWave-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["showMusic", "showMusicWave"] { defaults.set(true, forKey: key) }
        let model = HubModel(defaults: defaults)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { false }, speed: 2, trackMouse: false,
                                            wave: MusicWave(surface: notch, sampler: notch))
        presenter.lowPower = { false }
        presenter.menuHidden = { _ in false }
        presenter.playerPID = { _ in 404 }
        defer {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        model.setSong(song)
        presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
        #expect(notch.starts == 1 && notch.visible)
        let window = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let content = try #require(window.contentView as? NotchHostingView).rootView.content
        presenter.setPreviewOpen(true)
        #expect(notch.send == nil && !notch.visible)
        for _ in 0..<200 where notch.send == nil {
            #expect(content.settled || notch.starts == 1)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(content.settled && notch.starts == 2 && !notch.visible)
        let bars = try #require(model.openWave.bars)
        notch.send?(beat)
        #expect(heights(bars)[2] == 17)
        presenter.setPreviewOpen(false)
        for _ in 0..<300 where !notch.visible { try await Task.sleep(for: .milliseconds(10)) }
        #expect(notch.visible && notch.starts == 3 && model.openWave.bars == nil)
        #expect(notch.starts == notch.stops + 1)
    }
}
