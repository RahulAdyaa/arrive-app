import AppKit
import ArriveIPC
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class SoundBrowser: BrowserPlayback {
    var onChange: ((BrowserTrack?) -> Void)?
    var sent: BrowserTrack?
    func start(paths: HubPaths) {}
    func stop() {}
    func perform(_ track: BrowserTrack) { sent = track }
}

@MainActor private final class FakeSoundInput: SoundInput {
    var snapshot: (@MainActor ([SoundClient]) -> Void)?
    var groups: [SoundGroup] = []
    var replacements = 0
    var closes = 0
    func observe(_ changed: @escaping @MainActor ([SoundClient]) -> Void) { snapshot = changed }
    func replace(_ groups: [SoundGroup]) { self.groups = groups; replacements += 1 }
    func readings() async -> [SoundReading] { [] }
    func close() { closes += 1; snapshot = nil; groups = [] }
}

@MainActor private final class FakeSoundSurface: WaveSurface, WaveSampling {
    var starts = 0, stops = 0
    var still = false
    var showing: WaveSource?
    var icon: SoundApp?
    var last: [Float]?
    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) { starts += 1 }
    func stop() { stops += 1 }
    func reset() {}
    func setPlayer(_ player: WavePlayer?, heardSignal: Bool) { icon = player?.sound }
    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool) {
        showing = source
        still = reduceMotion
        if reduceMotion { last = nil } // WaveWings.show installs the still silhouette.
    }
    func hide(animated: Bool) { showing = nil }
    func levels(_ values: [Float]?) { last = values }
}

@MainActor struct AnySoundTests {
    private let chrome = SoundApp(key: "com.google.Chrome", name: "Google Chrome", path: "", pid: 32)
    private let web = SoundApp(key: "web", name: "Web audio", path: "", pid: 42)
    private let start = ContinuousClock.now
    private func at(_ tick: Int) -> SoundGate.Instant { start + .milliseconds(tick * 100) }
    private func feed(_ gate: inout SoundGate, _ app: SoundApp, _ ticks: Range<Int>, _ audible: Bool = true) {
        for i in ticks { gate.receive(app, audible: audible, at: at(i)) }
    }
    private func title(_ source: MusicSource, playing: Bool) -> MusicTrack {
        MusicTrack(source: source, title: "Test", artist: "", isPlaying: playing, canControl: true)
    }

    @Test func notificationSilenceAndGapsDoNotEarnTime() {
        var gate = SoundGate()
        feed(&gate, chrome, 0..<17)
        feed(&gate, chrome, 17..<100, false)
        #expect(gate.winner(at: at(100)) == nil)
        feed(&gate, chrome, 100..<119)
        #expect(gate.winner(at: at(119)) == nil)
        feed(&gate, chrome, 130..<131)
        #expect(gate.winner(at: at(130)) == nil)
        feed(&gate, chrome, 131..<151)
        #expect(gate.winner(at: at(150)) == chrome)
    }

    @Test func speechPausesMuteFastReturnAndColdReturn() {
        var gate = SoundGate()
        feed(&gate, web, 0..<10)
        feed(&gate, web, 10..<20, false)
        feed(&gate, web, 20..<29)
        #expect(gate.winner(at: at(28)) == nil)
        feed(&gate, web, 29..<30)
        #expect(gate.winner(at: at(29)) == web)
        for tick in 30..<69 { gate.signal(web, at: at(tick)) }
        #expect(gate.deadline == at(69))
        #expect(gate.winner(at: at(68)) == web)
        #expect(gate.winner(at: at(69)) == nil)
        feed(&gate, web, 80..<84)
        #expect(gate.winner(at: at(83)) == nil)
        feed(&gate, web, 84..<85)
        #expect(gate.winner(at: at(84)) == web)
        #expect(gate.winner(at: at(124)) == nil)
        feed(&gate, web, 390..<395)
        #expect(gate.winner(at: at(394)) == nil)
        feed(&gate, web, 395..<410)
        #expect(gate.winner(at: at(409)) == web)
    }

    @Test func shortSilentGapRetainsCardButExpiryRequiresFiveFreshWindows() {
        var gate = SoundGate()
        feed(&gate, chrome, 1..<21)
        #expect(gate.deadline == at(35))
        feed(&gate, chrome, 21..<31, false)
        #expect(gate.winner(at: at(30)) == chrome)
        feed(&gate, chrome, 31..<32)
        #expect(gate.deadline == at(46))
        #expect(gate.winner(at: at(46) - .milliseconds(1)) == chrome)
        gate.signal(chrome, at: at(46))
        #expect(gate.winner(at: at(46)) == nil)
        feed(&gate, chrome, 47..<51)
        #expect(gate.winner(at: at(50)) == nil)
        feed(&gate, chrome, 51..<52)
        #expect(gate.winner(at: at(51)) == chrome)
    }

    @Test func quietPeerCannotKeepAStoppedSourceVisible() throws {
        let input = FakeSoundInput()
        var now = at(20)
        let monitor = SoundMonitor(input: input, now: { now })
        monitor.enable()
        defer { monitor.disable() }
        input.snapshot?([SoundClient(app: web, object: 1, pid: 43, route: 1),
                         SoundClient(app: chrome, object: 2, pid: 33, route: 1)])
        let first = try #require(input.groups.first { $0.app == web })
        let second = try #require(input.groups.first { $0.app == chrome })
        let audible: UInt32 = (1 << 21) - 1
        monitor.accept([SoundReading(group: first, windows: audible, levels: nil, access: .receiving)])
        now = at(21)
        monitor.accept([SoundReading(group: second, windows: audible, levels: nil, access: .receiving)])
        #expect(monitor.current == chrome)
        // The first app's input is nonzero but below the meter threshold.
        // Its rounded heights are identical to exact zeros from the second.
        let flat = [Float](repeating: 0, count: 5)
        for tick in 22...60 {
            now = at(tick)
            monitor.accept([SoundReading(group: first, windows: 1, levels: flat, access: .receiving),
                            SoundReading(group: second, windows: 2, levels: flat, access: .noEvidence)])
            if tick < 36 { #expect(monitor.current == chrome) }
            else if tick < 60 { #expect(monitor.current == web) }
            else { #expect(monitor.current == nil) }
        }
    }

    @Test func newestSoundWinsAndEarlierSoundReturns() {
        var gate = SoundGate()
        feed(&gate, chrome, 0..<20)
        for i in 20..<40 { feed(&gate, web, i..<(i+1)); feed(&gate, chrome, i..<(i+1)) }
        #expect(gate.winner(at: at(39)) == web)
        feed(&gate, chrome, 40..<80)
        #expect(gate.winner(at: at(79)) == chrome)
        gate.setTitle(title(.spotify, playing: true), since: at(80))
        #expect(gate.winner(at: at(80)) == nil)
        feed(&gate, web, 81..<86)
        #expect(gate.winner(at: at(85)) == web)
        gate.setTitle(title(.spotify, playing: true), since: at(86))
        #expect(gate.winner(at: at(86)) == web)
    }

    @Test func pausingOrLosingATitleRequiresTwoFreshSeconds() {
        for source in [MusicSource.browser(.youtube), .browser(.youtubeMusic), .spotify, .appleMusic] {
            let app = SoundApp(key: source.bundleID, name: "Player", path: "", pid: 7)
            for next in [title(source, playing: false), nil] {
                var gate = SoundGate()
                feed(&gate, app, 0..<20)
                #expect(gate.winner(at: at(19)) == app)
                gate.setTitle(title(source, playing: true), since: at(20))
                feed(&gate, app, 21..<43)
                #expect(gate.winner(at: at(42)) == nil)
                gate.setTitle(next, since: at(43))
                #expect(gate.winner(at: at(43)) == nil)
                // A delayed batch includes sound from before the handoff.
                feed(&gate, app, 43..<49)
                #expect(gate.winner(at: at(48)) == nil)
                feed(&gate, app, 49..<63)
                #expect(gate.winner(at: at(62)) == nil)
                feed(&gate, app, 63..<64)
                #expect(gate.winner(at: at(63)) == app)
            }
        }
    }

    @Test func losingAndQualifyingTitlesAlsoOwnTheirApps() throws {
        var now = start
        var spotifyPID: pid_t? = 34
        let browser = SoundBrowser()
        let music = MusicMonitor(running: { $0 == .spotify ? spotifyPID : nil }, now: { now },
                                 browser: browser, send: { _, _, _ in throw PlayerEvents.Failure.unavailable })
        let input = FakeSoundInput()
        let meter = SoundMonitor(input: input, now: { now })
        let suite = "ArriveTitles-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, musicMonitor: music, soundMonitor: meter)
        let directory = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        model.paths = try HubPaths(directory: directory)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        model.setSoundDisplay(available: true)
        model.toggleMusic()
        model.toggleAnySound()
        let spotify = SoundApp(key: MusicSource.spotify.bundleID, name: "Spotify", path: "", pid: 34)
        input.snapshot?([SoundClient(app: spotify, object: 1, pid: 34, route: 1),
                         SoundClient(app: chrome, object: 2, pid: 33, route: 1)])
        func sound(_ app: SoundApp, _ windows: Int) throws {
            let group = try #require(input.groups.first(where: { $0.app == app }))
            meter.accept([SoundReading(group: group, windows: (1 << (windows + 1)) - 1, levels: nil)])
        }
        music.receive(.spotify, fields: ["Player State": "Playing", "Name": "One"])
        now = at(20)
        try sound(spotify, 20)
        now = at(40)
        let track = BrowserTrack(connection: UUID(), id: String(repeating: "a", count: 32),
            seq: 1, site: .youtube, title: "Two", artist: "", isPlaying: true, canControl: true,
            since: at(25))
        browser.onChange?(track)
        #expect(model.song?.browser == track)
        now = at(70)
        try sound(spotify, 20)
        #expect(model.song?.browser == track && model.sound == nil)
        // Pausing the losing player releases only that app, even though
        // the winning title hasn't changed. It must qualify from scratch.
        music.receive(.spotify, fields: ["Player State": "Paused"])
        now = at(89)
        try sound(spotify, 20)
        #expect(model.song?.browser == track)
        now = at(90)
        try sound(spotify, 1)
        #expect(model.sound == spotify)
        music.receive(.spotify, fields: ["Player State": "Playing"])
        #expect(model.song?.browser == track && model.sound == nil)
        now = at(96)
        try sound(spotify, 6)
        #expect(model.song?.browser == track && model.sound == nil)
        now = at(100)
        music.reconcile()
        #expect(model.song?.source == .spotify)
        now = at(121)
        try sound(chrome, 20)
        try sound(spotify, 20)
        #expect(model.song?.source == .spotify)
        spotifyPID = nil
        music.reconcile()
        #expect(model.song?.browser == track && model.sound == nil)
        browser.onChange?(nil)
        #expect(model.song == nil && model.sound == nil)
    }

    @Test func fourNewestGroupsMergeHelpersAndFallBackOnRemoval() {
        var selection = SoundSelection()
        let clients: [SoundClient] = (0..<5).map { (i: Int) -> SoundClient in
            let p = Int32(i + 2)
            let app = SoundApp(key: String(i), name: "Test", path: "", pid: p)
            return SoundClient(app: app, object: UInt32(i), pid: p, route: 1)
        }
        let helper = SoundClient(app: clients[4].app, object: 12, pid: 101, route: 1)
        selection.update(clients + [helper])
        #expect(selection.groups.map { $0.app.key } == ["4", "3", "2", "1"])
        #expect(selection.groups.first?.clients == [clients[4], helper])
        selection.update(clients.reversed())
        #expect(selection.groups.map { $0.app.key } == ["4", "3", "2", "1"])
        selection.update(Array(clients.prefix(4)))
        #expect(selection.groups.map { $0.app.key } == ["3", "2", "1", "0"])
    }

    @Test func absentBuffersUnreadableClientAndDisable() throws {
        let input = FakeSoundInput()
        var now = start
        let monitor = SoundMonitor(input: input, now: { now })
        let suite = "ArriveSound-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, soundMonitor: monitor)
        let directory = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        model.paths = try HubPaths(directory: directory)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(!model.showAnySound && !monitor.active)
        model.setSoundDisplay(available: true)
        model.toggleAnySound()
        #expect(!model.showMusic && monitor.active && defaults.bool(forKey: "showAnySound"))
        let snapshot = try #require(input.snapshot)
        let client = SoundClient(app: chrome, object: 1, pid: 33, route: 2)
        snapshot([client])
        snapshot([client])
        #expect(input.replacements == 1)
        let group = try #require(input.groups.first)
        monitor.accept([SoundReading(group: group, windows: 1, levels: nil)])
        #expect(model.sound == nil)
        now = at(20)
        let sample = SoundReading(group: group, windows: (1 << 21) - 1, levels: [1, 0, 0, 0, 1])
        monitor.accept([sample])
        #expect(model.sound == chrome && NotchPeek(model: model).player?.sound == chrome)
        // No new buffers, even if a previous height is still cached.
        let missing = SoundReading(group: group, windows: 1, levels: sample.levels, access: .noEvidence)
        now = at(34)
        monitor.accept([missing])
        #expect(model.sound == chrome)
        now = at(35)
        monitor.accept([missing])
        #expect(model.sound == nil)
        now = at(60)
        monitor.accept([sample])
        #expect(model.sound == chrome)
        // A failed native read omits the client from the new snapshot.
        snapshot([])
        #expect(input.groups.isEmpty)
        now = at(74)
        monitor.accept([sample])
        #expect(model.sound == chrome)
        now = at(75)
        monitor.accept([sample])
        #expect(model.sound == nil)
        snapshot([client])
        now = at(90)
        monitor.accept([sample])
        #expect(model.sound == chrome)
        model.toggleAnySound()
        snapshot([client])
        monitor.accept([sample])
        #expect(input.snapshot == nil && input.groups.isEmpty && input.closes == 1)
        #expect(!model.showAnySound && model.sound == nil && !monitor.active)
        #expect(!defaults.bool(forKey: "showAnySound"))
    }

    @Test func musicControlSurvivesMissingBuffersAndAudibleCompetition() throws {
        let browser = SoundBrowser()
        var now = start
        let music = MusicMonitor(running: { _ in nil }, now: { now }, browser: browser, send: { _, _, _ in nil })
        let input = FakeSoundInput()
        let meter = SoundMonitor(input: input, now: { now })
        let suite = "ArriveAny-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, musicMonitor: music, soundMonitor: meter)
        let directory = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        model.paths = try HubPaths(directory: directory)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        model.setSoundDisplay(available: true)
        model.toggleMusic()
        model.toggleAnySound()
        let track = BrowserTrack(connection: UUID(), id: String(repeating: "b", count: 32),
            seq: 1, site: .youtube, title: "One", artist: "", isPlaying: true, canControl: true,
            since: start - .seconds(2))
        browser.onChange?(track)
        input.snapshot?([SoundClient(app: chrome, object: 3, pid: 33, route: 1)])
        let group = try #require(input.groups.first)
        meter.accept([SoundReading(group: group, windows: 1, levels: nil)])
        #expect(model.sound == nil && model.song?.title == "One")
        model.musicCommand(.playPause)
        #expect(browser.sent == track)
        browser.sent = nil
        now = at(20)
        meter.accept([SoundReading(group: group, windows: (1 << 21) - 1, levels: nil)])
        #expect(model.sound == nil && model.song?.browser == track && input.groups.count == 1)
        input.snapshot?([SoundClient(app: web, object: 4, pid: 42, route: 1)])
        let other = try #require(input.groups.first)
        now = at(40)
        meter.accept([SoundReading(group: other, windows: (1 << 21) - 1, levels: nil)])
        #expect(model.sound == web && model.song == nil)
        // A different YouTube tab can be newer than the sound, even though
        // both tabs use the same bundle and MusicSource.
        let newer = BrowserTrack(connection: UUID(), id: String(repeating: "c", count: 32),
            seq: 1, site: .youtube, title: "New", artist: "", isPlaying: true, canControl: true,
            since: at(25))
        browser.onChange?(newer)
        #expect(model.song?.browser == newer && model.sound == nil)
        browser.onChange?(track)
        #expect(model.sound == web && model.song == nil)
        model.musicCommand(.playPause)
        #expect(browser.sent == nil)
        model.toggleAnySound()
        #expect(model.song?.browser == track && model.sound == nil && input.closes == 1)
        model.musicCommand(.playPause)
        #expect(browser.sent == track)
    }

    @Test func onlyAnAwakeNotchWithTheProfileLockCanObserveSound() throws {
        let suite = "ArriveDisplay-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        let input = FakeSoundInput()
        let meter = SoundMonitor(input: input)
        let model = HubModel(defaults: defaults, soundMonitor: meter)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        model.toggleAnySound()
        model.setSoundDisplay(available: true)
        #expect(!meter.active && input.snapshot == nil)
        model.setSoundDisplay(available: false)
        model.paths = try HubPaths(directory: directory)
        #expect(!meter.active)
        model.setSoundDisplay(available: true)
        let stale = try #require(input.snapshot)
        let client = SoundClient(app: chrome, object: 1, pid: 33, route: 2)
        stale([client])
        let group = try #require(input.groups.first)
        meter.accept([SoundReading(group: group, windows: (1 << 21) - 1, levels: nil)])
        #expect(model.sound == chrome)
        model.toggleNotch()
        #expect(!meter.active && input.snapshot == nil && input.groups.isEmpty && model.sound == nil)
        model.willSleep()
        model.didWake()
        #expect(!meter.active && input.closes == 1)
        model.toggleNotch()
        stale([client])
        #expect(meter.active && input.groups.isEmpty && model.sound == nil)
        model.willSleep()
        model.setSoundDisplay(available: false)
        model.setSoundDisplay(available: true)
        #expect(!meter.active && input.closes == 2)
        model.setSoundDisplay(available: false)
        model.didWake()
        #expect(!meter.active)
        model.setSoundDisplay(available: true)
        #expect(meter.active && input.snapshot != nil)
        model.paths = nil
        #expect(!meter.active && input.closes == 3)
        #expect(defaults.bool(forKey: "showAnySound"))
    }

    @Test func presenterKeepsCoveredTapsButClosesForSleepAndDisconnect() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let suite = "ArrivePanel-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        let input = FakeSoundInput()
        let meter = SoundMonitor(input: input)
        let model = HubModel(defaults: defaults, soundMonitor: meter)
        let notch = NotchPanelPresenter(model: model, reduceMotion: { true }, trackMouse: false)
        defer {
            notch.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        model.paths = try HubPaths(directory: directory)
        model.toggleAnySound()
        notch.refresh(summary: Summary(model), visible: true, screens: [])
        #expect(!meter.active)
        notch.checkDisplayPower(screens: [screen], asleep: { _ in 1 })
        notch.refresh(summary: Summary(model), visible: true, screens: [screen])
        #expect(!meter.active)
        notch.setDisplayAsleep(false)
        #expect(meter.active)
        notch.setPreviewOpen(true)
        notch.detailsVisible = { true }
        notch.refreshWave()
        notch.setPreviewOpen(false)
        #expect(input.closes == 0 && meter.active)
        notch.setDisplayAsleep(true)
        notch.refresh(summary: Summary(model), visible: true, screens: [screen])
        #expect(input.closes == 1 && !meter.active)
        notch.setDisplayAsleep(false)
        #expect(meter.active)
        notch.refresh(summary: Summary(model), visible: true, screens: [])
        notch.setDisplayAsleep(true)
        notch.setDisplayAsleep(false)
        #expect(!meter.active && input.closes == 2)
        notch.refresh(summary: Summary(model), visible: true, screens: [screen])
        #expect(meter.active)
        model.willSleep()
        notch.checkDisplayPower(screens: [screen], asleep: { _ in 1 })
        model.didWake()
        #expect(!meter.active && input.closes == 3)
        notch.setDisplayAsleep(false)
        #expect(meter.active)
    }

    @Test func aPlainSoundSaysWhereItMayComeFrom() {
        #expect(web.subtitle == "Safari or a web app" && web.symbol == "globe")
        let fallback = SoundApp(key: "other:2", name: "Another app", path: "", pid: 2)
        #expect(fallback.subtitle == "Playing sound" && fallback.symbol == "speaker.wave.2.fill")
    }

    @Test func sharedTapOutlivesHoverAndStillModes() throws {
        let input = FakeSoundInput()
        let monitor = SoundMonitor(input: input)
        monitor.enable()
        defer { monitor.disable() }
        input.snapshot?([SoundClient(app: chrome, object: 1, pid: 33, route: 1)])
        let group = try #require(input.groups.first)
        let spy = FakeSoundSurface()
        let wave = MusicWave(surface: spy, sampler: spy)
        let placement = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1500, height: 980),
            safeTop: 32, left: CGRect(x: 0, y: 948, width: 650, height: 32),
            right: CGRect(x: 850, y: 948, width: 650, height: 32)))
        let values: [Float] = [1, 0, 0, 1, 0]
        func apply(_ source: WaveSource, covered: Bool = false, reduced: Bool = false, low: Bool = false) {
            let player = WavePlayer(source: source, pid: chrome.pid, sound: source == .other ? chrome : nil)
            wave.update(player: player, playing: true, placement: placement, covered: covered,
                        reduceMotion: reduced, lowPower: low, shared: monitor)
        }
        apply(.youtube)
        monitor.accept([SoundReading(group: group, windows: 1, levels: values)])
        #expect(spy.last == values && spy.starts == 0)
        apply(.other, covered: true)
        monitor.accept([SoundReading(group: group, windows: (1 << 21) - 1, levels: values)])
        #expect(spy.showing == nil && monitor.current == chrome)
        apply(.other, reduced: true)
        monitor.accept([SoundReading(group: group, windows: 1, levels: values)])
        #expect(spy.still && spy.last == nil && spy.icon == chrome)
        apply(.other, low: true)
        for _ in 0..<2 { monitor.accept([SoundReading(group: group, windows: 1, levels: values)]) }
        #expect(!spy.still && spy.last == values && input.groups.count == 1 && input.replacements == 1)
        apply(.other)
        monitor.accept([SoundReading(group: group, windows: 1, levels: values)])
        #expect(spy.last == values && spy.showing == .other && input.replacements == 1)
        wave.disable()
        #expect(monitor.active && input.closes == 0 && spy.starts == 0)
    }
}
