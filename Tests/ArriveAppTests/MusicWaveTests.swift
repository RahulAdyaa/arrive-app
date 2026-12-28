import AppKit
import Testing
@testable import Arrive

@MainActor private final class WaveSpy: WaveSurface, WaveSampling {
    var starts: [WavePlayer] = []
    var stops = 0
    var resets = 0
    var visible = false
    var animatedExit = false
    var dots = false
    var still = false
    var levels: [Float]?
    var send: (@MainActor ([Float]?) -> Void)?

    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {
        starts.append(player)
        send = deliver
    }
    func stop() { stops += 1; send = nil }
    func reset() { resets += 1 }
    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool) {
        visible = true
        dots = paused
        still = reduceMotion
    }
    func levels(_ values: [Float]?) { levels = values }
    var cover: SongCover?
    func setCover(_ next: SongCover?) { cover = next }
    func hide(animated: Bool) { visible = false; animatedExit = animated }
}

@MainActor struct MusicWaveTests {
    private let spy = WaveSpy()
    private let player = WavePlayer(source: .spotify, pid: 404)
    private let camera = NotchPlacement(display: NSRect(x: 0, y: 0, width: 1500, height: 980), safeTop: 32,
        left: NSRect(x: 0, y: 948, width: 650, height: 32),
        right: NSRect(x: 850, y: 948, width: 650, height: 32))

    @Test func chromeWaveRequiresTheNewDisclosureAndLivePlayback() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let suite = "ArriveChromeWave-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "showMusic")
        defaults.set(true, forKey: "showMusicWave")
        let model = HubModel(defaults: defaults)
        let notch = NotchPanelPresenter(model: model, reduceMotion: { false }, trackMouse: false,
                                        wave: MusicWave(surface: spy, sampler: spy))
        notch.lowPower = { false }
        notch.menuHidden = { _ in false }
        notch.playerPID = { source in
            #expect(source.bundleID == "com.google.Chrome")
            return 404
        }
        defer {
            notch.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        func show(_ value: MusicTrack?) {
            model.setSong(value)
            notch.refresh(summary: Summary(model), visible: true, screens: [screen])
        }
        let playing = MusicTrack(browser: BrowserTrack(connection: UUID(), id: String(repeating: "a", count: 32),
            seq: 1, site: .youtube, title: nil, artist: nil, isPlaying: true, canControl: true, since: .now - .seconds(2)))
        show(playing)
        #expect(model.showMusicWave && !model.chromeWaveEnabled && spy.starts.isEmpty)
        model.confirmMusicWave()
        show(playing)
        #expect(spy.starts == [WavePlayer(source: .youtube, pid: 404)])
        show(MusicTrack(browser: BrowserTrack(connection: UUID(), id: String(repeating: "b", count: 32),
            seq: 2, site: .youtubeMusic, title: nil, artist: nil, isPlaying: true, canControl: true, since: .now - .seconds(2))))
        #expect(spy.starts.last == WavePlayer(source: .youtubeMusic, pid: 404))
        show(MusicTrack(browser: BrowserTrack(connection: UUID(), id: String(repeating: "b", count: 32),
            seq: 3, site: .youtubeMusic, title: nil, artist: nil, isPlaying: false, canControl: true, since: .now)))
        #expect(spy.send == nil && spy.dots)
        show(nil)
        #expect(!spy.visible && spy.send == nil)
    }

    @Test func lossOfOwnershipStopsAndRejectsLateBuffers() throws {
        let wave = MusicWave(surface: spy, sampler: spy)
        func apply(_ p: WavePlayer?, covered: Bool = false, reduced: Bool = false, power: Bool = false) {
            wave.update(player: p, playing: true, placement: camera, covered: covered,
                        reduceMotion: reduced, lowPower: power)
        }
        apply(player)
        apply(player)
        let late = try #require(spy.send)
        late([1, 0, 0, 0, 1])
        #expect(spy.levels != nil && spy.starts == [player])
        apply(player, covered: true)
        #expect(!spy.visible && spy.stops == 1 && spy.animatedExit)
        apply(player, reduced: true)
        #expect(spy.visible && spy.still && spy.send == nil)
        // Low Power Mode changes nothing about that.
        apply(player, reduced: true, power: true)
        #expect(spy.visible && spy.still && spy.send == nil)
        apply(player)
        let replacement = WavePlayer(source: .spotify, pid: 405)
        apply(replacement)
        late([1, 1, 1, 1, 1])
        #expect(spy.levels == nil && spy.starts == [player, player, replacement])
        apply(nil)
        #expect(!spy.visible && spy.stops == 3)
        wave.disable()
        #expect(spy.resets == 1)
    }

    @Test func lowPowerModeDrawsEverySecondFrameWithoutLosingABeat() async throws {
        let wave = MusicWave(surface: spy, sampler: spy)
        defer { wave.disable() }
        func apply(_ power: Bool, playing: Bool = true) {
            wave.update(player: player, playing: playing, placement: camera, covered: false, reduceMotion: false, lowPower: power)
        }
        func flat(_ level: Float) -> [Float] { [level, 0, 0, 0, 0] }
        func send(_ levels: [Float]...) -> [Float?] {
            levels.map { spy.levels = nil; spy.send?($0); return spy.levels?.first }
        }
        apply(true)
        #expect(spy.visible && !spy.still)
        // The beat of 0.9 is in a skipped frame, and shows in the next.
        #expect(send(flat(0.1), flat(0.9), flat(0.2), flat(0), flat(0), flat(0), flat(0)) == [0.1, nil, 0.9, nil, 0, nil, 0])
        // Switched during the song: every frame from the next one on.
        apply(false)
        #expect(send(flat(0.1), flat(0.2), flat(0.3)) == [0.1, 0.2, 0.3])
        apply(true)
        #expect(send(flat(0.1), flat(0.4), flat(0.2)) == [nil, 0.4, nil])
        // A frame left over from before the switch isn't lost either.
        apply(false)
        #expect(send(flat(0.1), flat(0.2)) == [0.2, 0.2])
        apply(true)
        #expect(spy.starts == [player] && spy.stops == 0)
        // The end of the signal never waits for a second frame.
        #expect(send(flat(1)) == [nil])
        spy.levels = flat(1)
        spy.send?(nil)
        #expect(spy.levels == nil)
        #expect(send(flat(0.1), flat(0.2), flat(0.1), flat(0.2), flat(0.3)) == [0.1, nil, 0.2, nil, 0.3])
        // Frames that aren't drawn count as signal too.
        spy.levels = flat(1)
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(70))
            spy.send?(flat(0.5))
            #expect(spy.levels != nil)
        }
        for _ in 0..<50 where spy.levels != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(spy.levels == nil)
        apply(true, playing: false)
        #expect(spy.dots && spy.send == nil)
    }

    @Test func coverIsHandedOverEvenWhileCoveredAndDroppedOnStop() throws {
        let wave = MusicWave(surface: spy, sampler: spy)
        let cover = try #require(SongCover(data: MadeUpCover.sunset))
        func apply(_ cover: SongCover?, covered: Bool = false) {
            wave.update(player: player, playing: true, placement: camera, covered: covered,
                        reduceMotion: false, lowPower: false, cover: cover)
        }
        apply(cover)
        #expect(spy.cover == cover)
        apply(nil, covered: true)
        #expect(spy.cover == nil)
        apply(cover, covered: true)
        #expect(spy.cover == cover && !spy.visible)
        wave.disable()
        #expect(spy.cover == nil)
    }

    @Test func exactZerosSettleAndRecoverWithoutRestart() {
        var silence = WaveSilence()
        let start = ContinuousClock.now
        let zero = [Float](repeating: 0, count: 5)
        let beat: [Float] = [0.5, 1, 0.9, 0.7, 0.1]
        func sample(_ ms: Int, zeroInput: Bool = true, levels: [Float]? = nil) -> [Float]? {
            silence.display(levels ?? zero, exactZero: zeroInput, now: start + .milliseconds(ms))
        }
        #expect(sample(0) == nil)
        #expect(sample(2_999) == nil)
        #expect(sample(3_000) == nil)
        #expect(sample(4_000) == nil)
        #expect(sample(4_034, zeroInput: false, levels: beat) == beat)
        #expect(sample(4_068) == nil)
        // An inaudibly quiet but nonzero buffer restarts the zero deadline.
        #expect(sample(7_000, zeroInput: false) == zero)
        #expect(sample(7_100) == nil)
        #expect(sample(10_099) == nil)
        #expect(sample(10_100) == nil)
    }

    @Test func coveredWingsRetractUnderTheHostAndRespectReducedMotion() throws {
        _ = NSApplication.shared
        let wings = WaveWings(orderFront: false)
        let wave = MusicWave(surface: wings, sampler: spy)
        func show(covered: Bool, reduced: Bool) {
            wave.update(player: player, playing: true, placement: camera, covered: covered,
                        reduceMotion: reduced, lowPower: false)
        }
        show(covered: false, reduced: false)
        show(covered: true, reduced: false)
        #expect(spy.stops == 1 && spy.send == nil)
        #expect(wings.body.animation(forKey: "bounds") != nil)
        show(covered: true, reduced: false)
        #expect(wings.body.animation(forKey: "bounds") != nil)
        show(covered: false, reduced: true)
        show(covered: true, reduced: true)
        #expect(wings.body.animation(forKey: "bounds") == nil)
        #expect(spy.starts == [player])
    }

    @Test func pauseOnlyFollowsPlayingAndResumeCancelsRetraction() async throws {
        let wave = MusicWave(surface: spy, sampler: spy, pauseDuration: .milliseconds(120))
        func play(_ playing: Bool) {
            wave.update(player: player, playing: playing, placement: camera, covered: false,
                        reduceMotion: false, lowPower: false)
        }
        play(false)
        #expect(!spy.visible)
        play(true)
        play(false)
        #expect(spy.visible && spy.dots && spy.stops == 1 && spy.send == nil)
        play(true)
        try await Task.sleep(for: .milliseconds(160))
        #expect(spy.visible && !spy.dots)
        // Repeating the pause must not restart its countdown: if it did, the
        // wave would never hide here. The wait itself can be generous.
        let end = ContinuousClock.now + .seconds(10)
        repeat {
            play(false)
            try await Task.sleep(for: .milliseconds(20))
        } while spy.visible && .now < end
        #expect(!spy.visible && spy.stops == 2)
    }

    @Test func invalidPlayerUsesStillFallbackWithoutOpeningATap() async throws {
        let sampler = WaveCapture()
        var deliveries = 0
        sampler.start(WavePlayer(source: .appleMusic, pid: -1)) { levels in
            #expect(levels == nil)
            deliveries += 1
        }
        defer { sampler.stop() }
        for _ in 0..<50 where deliveries == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(deliveries == 1)
    }

    @Test func presenterTracksVisibilitySleepEnergyRelaunchAndAlarm() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let suite = "ArriveWaveTest-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "showMusic")
        defaults.set(true, forKey: "showMusicWave")
        let model = HubModel(defaults: defaults)
        let wave = MusicWave(surface: spy, sampler: spy)
        var reduced = false, lowPower = false, hidden = false, details = false
        var pid: pid_t = player.pid
        let notch = NotchPanelPresenter(model: model, reduceMotion: { reduced }, trackMouse: false, wave: wave)
        notch.lowPower = { lowPower }
        notch.menuHidden = { _ in hidden }
        notch.playerPID = { _ in pid }
        notch.detailsVisible = { details }
        defer {
            notch.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        model.setSong(MusicTrack(source: .spotify, title: "Demo", artist: "Fixture", isPlaying: true,
                                 canControl: false))
        model.onRingChange = { [weak notch] in notch?.updateRing() }
        model.onChange = { [weak notch, weak model] in
            if let model { notch?.refresh(summary: Summary(model), visible: true, screens: [screen]) }
        }
        model.onChange?()
        #expect(spy.starts == [player])
        notch.setDisplayAsleep(true)
        #expect(!spy.visible && spy.send == nil)
        notch.setDisplayAsleep(false)
        #expect(spy.visible && spy.send != nil)
        hidden = true
        notch.refreshWave()
        #expect(!spy.visible && spy.send == nil)
        hidden = false
        reduced = true
        notch.refreshWave()
        #expect(spy.visible && spy.still && spy.send == nil)
        reduced = false
        notch.refreshWave()
        #expect(!spy.still && spy.send != nil)
        // Switched during the song, both ways, without listening anew.
        let starts = spy.starts.count, stops = spy.stops
        for low in [true, false, true] {
            lowPower = low
            notch.refreshWave()
            #expect(spy.visible && !spy.still && spy.send != nil && spy.starts.count == starts && spy.stops == stops)
        }
        lowPower = false
        pid += 1
        notch.refreshWave()
        #expect(spy.starts.last?.pid == pid)
        details = true
        notch.refreshWave()
        #expect(!spy.visible && spy.send == nil)
        details = false
        notch.updateRing()
        #expect(spy.visible && spy.send != nil)
        var now = Date()
        let engine = ClockEngine(paths: nil, now: { now }, automatic: false)
        try model.installClocks(engine, play: {})
        _ = try engine.timer(seconds: 60)
        now.addTimeInterval(60)
        engine.tick()
        #expect(model.ringing != nil && !spy.visible && spy.send == nil)
        model.stopRinging()
        notch.resetPeek()
        notch.refreshWave()
        #expect(spy.visible)
        model.toggleMusicWave()
        #expect(!spy.visible && spy.send == nil)
    }
}
