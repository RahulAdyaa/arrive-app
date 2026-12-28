import AppKit
import ArriveIPC
import Testing
@testable import Arrive

@MainActor private final class PlaybackFixture: BrowserPlayback {
    var onChange: ((BrowserTrack?) -> Void)?
    var commands = [BrowserTrack]()
    var active = false
    func start(paths: HubPaths) { active = true }
    func stop() { active = false }
    func perform(_ track: BrowserTrack) { commands.append(track) }
}

@MainActor struct MusicBrowserTests {
    private let playback = PlaybackFixture()
    private let connection = UUID()
    private let path = URL(fileURLWithPath: "/private/tmp/arrive-music-" + UUID().uuidString, isDirectory: true)

    private func browser(_ since: ContinuousClock.Instant, seq: Int = 1, playing: Bool = true,
                         controls: Bool = true, site: MediaSite = .youtube) -> BrowserTrack {
        BrowserTrack(connection: connection, id: String(repeating: "a", count: 32), seq: seq,
                     site: site, title: "Northbound", artist: "Elm Court", isPlaying: playing,
                     canControl: controls, since: since)
    }

    @Test func latestEligibleStartWinsAndTiesDoNotSwitch() throws {
        var now = ContinuousClock.now
        let monitor = MusicMonitor(running: { $0 == .spotify ? 34 : nil }, now: { now }, browser: playback,
                                   send: { _, _, _ in throw PlayerEvents.Failure.unavailable })
        var changes = [MusicSource]()
        monitor.onChange = { song in
            if let song, changes.last != song.source { changes.append(song.source) }
        }
        monitor.start(paths: try HubPaths(directory: path))
        defer { monitor.stop(); try? FileManager.default.removeItem(at: path) }
        let nativeStart = now
        monitor.receive(.spotify, fields: ["Player State": "Playing", "Name": "Summer"])
        now += .seconds(3)
        playback.onChange?(browser(nativeStart))
        #expect(monitor.current?.source == .spotify)
        let webStart = now - .seconds(1)
        playback.onChange?(browser(webStart, seq: 2))
        #expect(monitor.current?.source == .browser(.youtube))
        monitor.receive(.spotify, fields: ["Player State": "Playing", "Name": "Autumn"])
        playback.onChange?(browser(webStart, seq: 3))
        #expect(monitor.current?.browser?.seq == 3)
        monitor.receive(.spotify, fields: ["Player State": "Paused"])
        monitor.receive(.spotify, fields: ["Player State": "Playing"])
        now += .milliseconds(999)
        monitor.reconcile()
        #expect(monitor.current?.source == .browser(.youtube))
        now += .milliseconds(1)
        monitor.reconcile()
        #expect(monitor.current?.source == .spotify)
        playback.onChange?(browser(webStart, seq: 4))
        #expect(changes == [.spotify, .browser(.youtube), .spotify])
        monitor.receive(.spotify, fields: ["Player State": "Paused"])
        #expect(monitor.current?.source == .browser(.youtube))
        now += .seconds(1)
        playback.onChange?(browser(now, seq: 5, playing: false))
        #expect(monitor.current?.isPlaying == false && monitor.current?.source == .browser(.youtube))
        playback.onChange?(nil)
        #expect(monitor.current?.source == .spotify && monitor.current?.isPlaying == false)
    }

    @Test func musicHandoffNeverRevealsRecentlyPausedSpotify() throws {
        var now = ContinuousClock.now
        let monitor = MusicMonitor(running: { $0 == .spotify ? 34 : nil }, now: { now }, browser: playback,
                                   send: { _, _, _ in throw PlayerEvents.Failure.unavailable })
        monitor.start(paths: try HubPaths(directory: path))
        defer { monitor.stop(); try? FileManager.default.removeItem(at: path) }
        monitor.receive(.spotify, fields: ["Player State": "Playing", "Name": "Summer"])
        now += .seconds(2)
        monitor.reconcile()
        monitor.receive(.spotify, fields: ["Player State": "Paused"])
        #expect(monitor.current?.source == .spotify)
        let start = now
        now += .seconds(2)
        playback.onChange?(browser(start, site: .youtubeMusic))
        var seen = [MusicSource?]()
        monitor.onChange = { seen.append($0?.source) }
        playback.onChange?(browser(start, seq: 2, controls: false, site: .youtubeMusic))
        #expect(monitor.current?.browser?.canControl == false)
        now += .milliseconds(600)
        monitor.reconcile()
        let next = BrowserTrack(connection: connection, id: String(repeating: "b", count: 32),
                                seq: 3, site: .youtubeMusic, title: "Arrival", artist: "Elm Court",
                                isPlaying: true, canControl: true, since: start)
        playback.onChange?(next)
        #expect(monitor.current?.browser == next)
        #expect(!seen.isEmpty && seen.allSatisfy { $0 == .browser(.youtubeMusic) })
        playback.onChange?(nil)
        #expect(monitor.current?.source == .spotify)
    }

    @Test func controlsAreBoundToTheBrowserSnapshotAndNeverSendAppleEvents() throws {
        let monitor = MusicMonitor(running: { source in
            #expect(!source.isBrowser)
            return nil
        }, browser: playback, send: { _, _, _ in
            Issue.record("Chrome must never receive an Apple Event")
            return nil
        })
        let suite = "ArrivePlayback-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, musicMonitor: monitor)
        model.paths = try HubPaths(directory: path)
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: path)
        }
        model.startMusicIfEnabled()
        #expect(!playback.active)
        model.toggleMusic()
        #expect(playback.active)
        let start = ContinuousClock.now - .seconds(2)
        let first = browser(start)
        let next = browser(start, seq: 2)
        playback.onChange?(first)
        let stale = model.song
        playback.onChange?(next)
        #expect(stale != model.song)
        model.setSong(stale)
        model.musicCommand(.playPause)
        #expect(playback.commands.isEmpty)
        model.setSong(monitor.current)
        model.musicCommand(.previous)
        model.musicCommand(.next)
        #expect(playback.commands.isEmpty)
        model.musicCommand(.playPause)
        #expect(playback.commands == [next])
        #expect(model.song?.isPlaying == true)
        playback.onChange?(browser(start, seq: 3, playing: false, controls: false))
        model.musicCommand(.playPause)
        #expect(playback.commands == [next])
        #expect(model.visible.isEmpty && model.active.isEmpty && model.store.group == nil)
        #expect(defaults.persistentDomain(forName: suite)?.description.contains("Northbound") != true)
        let late = playback.onChange
        model.toggleMusic()
        late?(first)
        #expect(!playback.active && playback.onChange == nil && model.song == nil)
        #expect(throws: PlayerEvents.Failure.unavailable) {
            try PlayerEvents.perform(.playPause, to: .browser(.youtube), pid: 404, running: { true }) { _, _ in
                Issue.record("Browser action escaped to the native transport")
                return .null()
            }
        }
    }

    #if DEBUG
    @Test func settledHoverRejectsStaleBrowserControlsAndForwardsTheDisplayedOne() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let monitor = MusicMonitor(running: { _ in nil }, browser: playback, send: { _, _, _ in
            Issue.record("Browser controls must stay on the browser connection")
            return nil
        })
        let suite = "ArriveBrowserHover-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let model = HubModel(defaults: defaults, musicMonitor: monitor, songGap: .zero)
        model.paths = try HubPaths(directory: path)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { true }, speed: 3, trackMouse: false)
        defer {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: path)
        }
        func refresh() { presenter.refresh(summary: Summary(model), visible: true, screens: [screen]) }
        model.toggleMusic()
        let start = ContinuousClock.now - .seconds(2)
        playback.onChange?(browser(start))
        refresh()
        let panel = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        panel.alphaValue = 0
        let host = try #require(panel.contentView as? NotchHostingView)
        let content = host.rootView.content
        presenter.setPreviewOpen(true)
        panel.ignoresMouseEvents = true
        let deadline = ContinuousClock.now + .seconds(3)
        while !content.settled && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(content.settled && content.peek?.layout.musicOnly == true)
        let old = try #require(content.peek?.player)
        let next = browser(start, seq: 2)
        playback.onChange?(next)
        // First while the displayed card lags behind the monitor, then after
        // an identical-looking heartbeat has replaced the button's route.
        host.rootView.onSong(old, .playPause)
        refresh()
        let displayed = try #require(content.peek?.player)
        try #require(content.settled && displayed.song?.browser == next)
        host.rootView.onSong(old, .playPause)
        #expect(playback.commands.isEmpty)
        host.rootView.onSong(displayed, .playPause)
        #expect(playback.commands == [next])
        #expect(content.peek?.player?.isPlaying == true && !panel.isKeyWindow)
        playback.onChange?(nil)
        refresh()
        host.rootView.onSong(displayed, .playPause)
        #expect(content.peek?.player == nil && playback.commands == [next])
    }
    #endif

    @Test func shortPlaybackDoesNotTakeAPausedCard() throws {
        var now = ContinuousClock.now
        let monitor = MusicMonitor(running: { $0 == .spotify ? 34 : nil }, now: { now }, browser: playback,
                                   send: { _, _, _ in throw PlayerEvents.Failure.unavailable })
        monitor.start(paths: try HubPaths(directory: path))
        defer { monitor.stop(); try? FileManager.default.removeItem(at: path) }
        playback.onChange?(browser(now - .milliseconds(999)))
        #expect(monitor.current == nil)
        playback.onChange?(browser(now - .seconds(300), seq: 2, playing: false))
        #expect(monitor.current == nil)
        let paused = browser(now - .seconds(2), seq: 3, playing: false, site: .youtubeMusic)
        playback.onChange?(paused)
        monitor.receive(.spotify, fields: ["Player State": "Playing"])
        now += .milliseconds(500)
        monitor.receive(.spotify, fields: ["Player State": "Paused"])
        monitor.receive(.spotify, fields: ["Player State": "Paused", "Name": "Refresh"])
        #expect(monitor.current?.browser == paused)
        playback.onChange?(nil)
        #expect(monitor.current == nil)
    }
}
