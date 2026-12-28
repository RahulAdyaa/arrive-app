import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class PanelPlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var commands = [NowPlayingItem]()
    func start() {}
    func stop() {}
    var skips = [MusicCommand]()
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {
        if command == .playPause { commands.append(item) } else { skips.append(command) }
    }
}

@MainActor private final class PanelBrowser: BrowserPlayback {
    var onChange: ((BrowserTrack?) -> Void)?
    var commands = [BrowserTrack]()
    func start(paths: HubPaths) {}
    func stop() {}
    func perform(_ track: BrowserTrack) { commands.append(track) }
}

@MainActor struct PanelInteractionTests {
    @Test func oneOpenPanelTracksPlaybackAndRejectsStaleButtons() async throws {
        guard #available(macOS 14.2, *) else { return }
        _ = NSApplication.shared
        let name = "ArrivePanel-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        for key in ["hasLaunched", "showMusic", "showAnySound", "showNowPlaying"] {
            defaults.set(true, forKey: key)
        }
        let player = PanelPlayer()
        let browser = PanelBrowser()
        let music = MusicMonitor(running: { _ in nil }, browser: browser, send: { _, _, _ in
            Issue.record("Panel controls must stay on the simulated connection")
            return nil
        })
        let model = HubModel(defaults: defaults, musicMonitor: music,
                             soundMonitor: SoundMonitor(input: PermissionInput()), nowPlaying: player, songGap: .zero)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        model.startMusicIfEnabled()

        var closed = false
        let host = NSHostingView(rootView: ActivityPanel(model: model, close: { closed = true }, solid: true))
        let panel = show(host)
        panel.cancel = { closed = true }
        panel.makeFirstResponder(host)
        defer { panel.orderOut(nil); panel.contentView = nil }
        // Keep the same mounted view. HubModel batches its publications on the next display frame.
        func layout() async throws {
            try await Task.sleep(for: .milliseconds(65))
            panel.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
        /// Play/pause, in the middle below the time.
        func clickPlayer() throws {
            try click(panel, x: host.bounds.midX, y: host.bounds.height - 146)
        }

        try await layout()
        let emptyHeight = host.bounds.height
        let app = SoundApp(key: "com.brave.Browser", name: "Brave", path: "", pid: 42)
        let playing = try item(playing: true)
        let paused = try item(playing: false)
        model.setSound(app)
        player.onChange?(playing)
        let token = try #require(model.nowPlayingCard?.action)
        try await layout()
        try clickPlayer()
        #expect(player.commands == [playing])
        player.onChange?(paused)
        model.setSound(nil)
        model.controlNowPlaying(token)
        #expect(player.commands == [playing])
        try await layout()
        try clickPlayer()
        #expect(player.commands == [playing, paused])
        player.onChange?(nil)

        let connection = UUID()
        let start = ContinuousClock.now - .seconds(2)
        func track(_ seq: Int, playing: Bool) -> BrowserTrack {
            BrowserTrack(connection: connection, id: String(repeating: "a", count: 32), seq: seq,
                         site: .youtube, title: "Demo", artist: "Channel", isPlaying: playing,
                         canControl: true, since: start)
        }
        let first = track(1, playing: true)
        let next = track(2, playing: false)
        browser.onChange?(first)
        try await layout()
        try clickPlayer()
        #expect(browser.commands == [first])
        // The player has changed before the panel can redraw. The old button must not resume it.
        browser.onChange?(next)
        try clickPlayer()
        #expect(browser.commands == [first])
        try await layout()
        try clickPlayer()
        #expect(browser.commands == [first, next])

        try click(panel, x: host.bounds.width - 46, y: 34)
        #expect(model.stopwatch?.isRunning == true)
        try await layout()
        try clickPlayer()
        #expect(browser.commands == [first, next, next])
        browser.onChange?(nil)
        model.resetStopwatch()
        try await layout()
        #expect(host.bounds.height == emptyHeight)
        #expect(!closed)
        try click(panel, x: host.bounds.width - 46, y: 34)
        #expect(model.stopwatch?.isRunning == true)
        try await layout()
        let stopwatchHeight = host.bounds.height
        try model.installClocks(ClockEngine(paths: nil, automatic: false), play: {})
        try model.startTimer(seconds: 300)
        try await layout()
        let timerHeight = host.bounds.height
        #expect(timerHeight > stopwatchHeight && !closed)
        let now = Date()
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                  title: "Compile", state: .running, startedAt: now, updatedAt: now))
        try await layout()
        #expect(host.bounds.height > timerHeight && !closed)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        panel.sendEvent(escape)
        #expect(closed && model.stopwatch?.isRunning == true)
    }

    private func item(playing: Bool) throws -> NowPlayingItem {
        let data = Data("""
        {"bundleIdentifier":"com.brave.Browser","processIdentifier":42,"title":"Demo","playing":\(playing),
         "supportedCommands":[{"id":0,"enabled":true},{"id":1,"enabled":true}]}
        """.utf8)
        return try #require(try NowPlayingDecoder.snapshot(data))
    }

    @Test func alarmOpensTheEditorFromBothShortcutLayouts() throws {
        _ = NSApplication.shared
        let name = "ArriveShortcuts-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: name) }
        for width: CGFloat in [220, 130] {
            var entry: ClockEntry?
            let host = NSHostingView(rootView: PanelClockShortcuts(model: model, width: width,
                open: { entry = $0 }).frame(width: width))
            let panel = show(host)
            defer { panel.orderOut(nil); panel.contentView = nil }
            try click(panel, x: width / 2, y: host.bounds.midY)
            #expect(entry == .alarm && model.stopwatch == nil)
        }
    }

    @Test func timerPresetStartsAClockAndCustomOpensEditor() throws {
        _ = NSApplication.shared
        let name = "ArriveTimerPresets-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: name) }
        let engine = ClockEngine(paths: nil, automatic: false)
        try model.installClocks(engine, play: {})
        // Exercise the actual menu actions offscreen without opening a system menu.
        var custom = false
        let host = NSHostingView(rootView: VStack(spacing: 8) {
            TimerPresets(model: model) { custom = true }
        }.buttonStyle(.plain).frame(width: 180))
        let panel = show(host)
        defer { panel.orderOut(nil); panel.contentView = nil }
        try click(panel, x: host.bounds.midX, y: host.bounds.height - 8)
        #expect(engine.pending.map(\.title) == ["5 min timer"] && !custom)
        try click(panel, x: host.bounds.midX, y: 8)
        #expect(engine.pending.count == 1 && custom)
    }

    private func show(_ host: NSView) -> FloatingPanel {
        let panel = FloatingPanel(shadow: false, allowsKeyboard: true)
        panel.setContentSize(host.fittingSize)
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -15_000, y: -15_000))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        return panel
    }

    private func click(_ panel: FloatingPanel, x: CGFloat, y: CGFloat) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
    }
}
