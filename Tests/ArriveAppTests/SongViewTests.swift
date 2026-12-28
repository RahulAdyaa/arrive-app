import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor private final class ViewPlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var sent = [MusicCommand]()
    func start() {}
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) { sent.append(command) }
}

@MainActor struct SongViewTests {
    private let spotify = MusicTrack(source: .spotify, title: "Evening Trains", artist: "North Window",
                                     isPlaying: true, canControl: true)
    private let brave = SoundApp(key: "com.brave.Browser", name: "Brave", path: "", pid: 42)

    private func suite(_ keys: [String] = []) throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: "SongView-" + UUID().uuidString))
        for key in keys { defaults.set(true, forKey: key) }
        return defaults
    }

    private func item(_ title: String? = "Roadside Rain", playing: Bool = true, commands: [Int] = [0, 1, 4, 5]) throws -> NowPlayingItem {
        var raw: [String: Any] = ["bundleIdentifier": brave.key, "processIdentifier": 42, "playing": playing,
                                  "supportedCommands": commands.map { ["id": $0, "enabled": true] as [String: Any] }]
        raw["title"] = title
        return try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: raw)))
    }

    /// A model that hears `ViewPlayer`, as with every playback switch on.
    private func listening(gap: Duration = .milliseconds(1500)) throws -> (HubModel, ViewPlayer) {
        let player = ViewPlayer()
        let defaults = try suite(["hasLaunched", "showMusic", "showAnySound", "showNowPlaying"])
        defaults.set(["codex", "claude"], forKey: "agentProviders")
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: PermissionInput()),
                             nowPlaying: player, songGap: gap)
        model.paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/SongView-" + UUID().uuidString))
        model.setSoundDisplay(available: true)
        return (model, player)
    }

    private func close(_ model: HubModel) {
        model.stop()
        if let folder = model.paths?.directory { try? FileManager.default.removeItem(at: folder) }
    }

    private func job(_ model: HubModel, _ title: String = "Compile") throws {
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1, title: title,
                                  state: .running, startedAt: .now, updatedAt: .now))
    }

    private func agent(_ model: HubModel, _ id: String) {
        model.agents.receive(.init(provider: .codex, session: id, event: "UserPromptSubmit", owner: getpid(), project: id))
    }

    // MARK: What it shows and which buttons work

    @Test func labelsFallBackToTheAppAndThenTheState() {
        let song = SongPlayer(song: spotify)
        #expect((song.title, song.artist) == ("Evening Trains", "North Window"))
        #expect(SongPlayer(song: MusicTrack(source: .spotify, title: "Late Light", artist: "", isPlaying: true,
                                            canControl: true)).artist == "Spotify")
        let untitled = SongPlayer(song: MusicTrack(source: .spotify, title: "", artist: "", isPlaying: false, canControl: true))
        #expect((untitled.title, untitled.artist) == ("Spotify", "Paused") && untitled.isSong)
        let video = SongPlayer(sound: brave, card: NowPlayingCard(title: "Rain", artist: nil, playing: true, action: nil))
        #expect((video.title, video.artist) == ("Rain", "Brave") && video.isSong)
        let plain = SongPlayer(sound: brave)
        #expect((plain.title, plain.artist) == ("Brave", "Playing sound") && !plain.isSong)
    }

    @Test func onlyWorkingButtonsAreOffered() {
        let all: [MusicCommand] = [.previous, .playPause, .next]
        #expect(all.filter(SongPlayer(song: spotify).offers) == all)
        #expect(all.filter(SongPlayer(song: spotify.controls(false)).offers).isEmpty)
        let card = NowPlayingCard(title: "Rain", artist: nil, playing: true, action: UUID())
        #expect(all.filter(SongPlayer(sound: brave, card: card).offers) == [.playPause])
        #expect(all.filter(SongPlayer(sound: brave, card: card, skips: SongSkips(token: UUID(), back: false, forward: true)).offers)
                == [.playPause, .next])
        // Chrome's extension only plays and pauses. macOS may know the rest.
        let tube = MusicTrack(source: .browser(.youtube), title: "Rain", artist: "", isPlaying: true, canControl: true)
        #expect(all.filter(SongPlayer(song: tube).offers) == [.playPause])
        #expect(all.filter(SongPlayer(song: tube, skips: SongSkips(token: UUID(), back: true, forward: true)).offers) == all)
        var held = SongPlayer(song: spotify)
        held.held = true
        #expect(all.filter(held.offers) == all && all.filter(held.can).isEmpty)
    }

    @Test func aPressCountsOnlyForTheSongItWasDrawnWith() throws {
        guard #available(macOS 14.2, *) else { return }
        let (model, player) = try listening()
        defer { close(model) }
        model.setSound(brave)
        player.onChange?(try item())
        let shown = try #require(model.player)
        for command in [MusicCommand.previous, .playPause, .next] { model.press(command, on: shown) }
        #expect(player.sent == [.previous, .playPause, .next])
        player.onChange?(try item(playing: false))
        model.press(.playPause, on: shown)
        #expect(player.sent.count == 3)
        player.onChange?(try item())
        player.onChange?(try item("Night Crossing"))
        for command in [MusicCommand.previous, .playPause, .next] { model.press(command, on: shown) }
        #expect(player.sent.count == 3)
    }

    // MARK: Between two songs

    @Test func theLastSongStaysForAMomentBetweenSongs() async throws {
        guard #available(macOS 14.2, *) else { return }
        let (model, player) = try listening(gap: .milliseconds(250))
        defer { close(model) }
        model.setSound(brave)
        player.onChange?(try item())
        #expect(model.player?.title == "Roadside Rain" && model.player?.held == false)
        // Nothing but sound, then nothing at all, then the next song.
        player.onChange?(nil)
        #expect(model.player?.title == "Roadside Rain" && model.player?.held == true)
        let gap = try #require(model.player)
        model.press(.playPause, on: gap)
        #expect(player.sent.isEmpty)
        model.setSound(nil)
        #expect(model.player?.title == "Roadside Rain")
        #expect(NotchPeek(model: model).layout.music == .song)
        model.setSound(brave)
        player.onChange?(try item("Night Crossing"))
        #expect(model.player?.title == "Night Crossing" && model.player?.held == false)
        // Without a next song it gives way, once.
        player.onChange?(nil)
        var changes = 0
        model.onChange = { changes += 1 }
        for _ in 0..<60 where model.player?.held == true { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.player == SongPlayer(sound: brave, wave: true))
        try await Task.sleep(for: .milliseconds(60))
        #expect(changes > 0)
        model.onChange = nil
        model.setSound(nil)
        #expect(model.player == nil)
    }

    @Test func turningPlaybackOffClearsTheSongAtOnce() throws {
        guard #available(macOS 14.2, *) else { return }
        for off in [{ $0.toggleNowPlaying() }, { $0.toggleAnySound() }] as [(HubModel) -> Void] {
            let (model, player) = try listening()
            defer { close(model) }
            model.setSound(brave)
            player.onChange?(try item())
            #expect(model.player?.isSong == true)
            off(model)
            #expect(model.player?.isSong != true)
        }
        let (model, _) = try listening()
        defer { close(model) }
        model.setSong(spotify)
        model.toggleMusic()
        #expect(model.player == nil)
    }

    // MARK: Layout

    @Test func musicAloneIsNarrowAndEverythingElseGetsAStrip() throws {
        guard #available(macOS 14.2, *) else { return }
        let (model, player) = try listening(gap: .zero)
        defer { close(model) }
        model.setSound(brave)
        var peek = NotchPeek(model: model)
        #expect(peek.layout.musicOnly && peek.layout.music == .sound && peek.height == 66)
        player.onChange?(try item())
        peek = NotchPeek(model: model)
        #expect(peek.layout.musicOnly && peek.layout.music == .song && peek.height == 140)

        try job(model)
        peek = NotchPeek(model: model)
        #expect(!peek.layout.musicOnly && !peek.layout.companion && peek.rows.count == 1)
        #expect(peek.cardHeight == 42 && peek.height == 4 + 42 + 52 + 12)
        // Two jobs can be grouped, so the wait card stays beside them.
        try job(model)
        peek = NotchPeek(model: model)
        #expect(peek.canWait && peek.layout.companion && peek.player != nil && peek.height == 4 + 80 + 52 + 12)
        for _ in 0..<3 { try job(model) }
        peek = NotchPeek(model: model)
        #expect(peek.more == 2 && peek.cardHeight == 3 * 38 + 4 + 15)
        #expect(peek.height == 4 + peek.cardHeight + 52 + 12 && peek.height <= NotchPeek.maximumHeight)

        agent(model, "one")
        peek = NotchPeek(model: model)
        #expect(peek.agents.count == 1 && peek.layout.footer && peek.height == 4 + 43 + 22 + 52 + 12)
        agent(model, "two")
        agent(model, "three")
        #expect(NotchPeek(model: model).height == NotchPeek.maximumHeight)
        player.onChange?(nil)
        model.setSound(brave)
        #expect(NotchPeek(model: model).height == NotchPeek.maximumHeight - 17)
        model.setSound(nil)
        #expect(NotchPeek(model: model).height == NotchPeek.maximumHeight - 52)
    }

    @Test func theFooterIsNoLongerForMusic() throws {
        let defaults = try suite()
        defaults.set(["codex"], forKey: "agentProviders")
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        agent(model, "one")
        model.setSong(spotify)
        let peek = NotchPeek(model: model)
        #expect(!peek.layout.footer && peek.height == 4 + 43 + 52 + 12)
    }

    @Test func theLayoutStaysUntilThePointerLeaves() throws {
        let defaults = try suite()
        defaults.set(["codex"], forKey: "agentProviders")
        let model = HubModel(defaults: defaults, songGap: .zero)
        defer { model.stop() }
        model.setSong(spotify)
        let open = NotchPeek(model: model)
        try job(model)
        agent(model, "one")
        var held = NotchPeek(model: model, keeping: open.layout)
        #expect(held.layout == open.layout && held.height == open.height && held.rows.isEmpty && held.agents.isEmpty)
        #expect(!held.canWait && !held.needsClock)
        model.setSong(nil)
        held = NotchPeek(model: model, keeping: open.layout)
        #expect(held.layout == open.layout && held.player == nil)

        model.setSong(spotify)
        let list = NotchPeek(model: model)
        #expect(list.layout.agents == 1 && list.layout.footer)
        agent(model, "two")
        held = NotchPeek(model: model, keeping: list.layout)
        #expect(held.agents.count == 1 && held.extraAgents == 1 && held.height == list.height)
        // Opened without music, the next song waits too.
        model.setSong(nil)
        let quiet = NotchPeek(model: model)
        model.setSong(spotify)
        #expect(NotchPeek(model: model, keeping: quiet.layout).player == nil)
    }

    @Test func aPlainSoundMayGrowIntoASongButNeverShrinksBack() throws {
        guard #available(macOS 14.2, *) else { return }
        let (model, player) = try listening(gap: .zero)
        defer { close(model) }
        model.setSound(brave)
        let plain = NotchPeek(model: model)
        player.onChange?(try item())
        let song = NotchPeek(model: model, keeping: plain.layout)
        #expect(plain.height == 66 && song.height == 140)
        player.onChange?(nil)
        let back = NotchPeek(model: model, keeping: song.layout)
        #expect(back.height == 140 && back.player?.isSong == false)
    }

    // MARK: Geometry

    private func placement() throws -> NotchPlacement {
        try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1512, height: 982), safeTop: 32,
                                    left: CGRect(x: 0, y: 950, width: 663.5, height: 32),
                                    right: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)))
    }

    private func hover(_ peek: NotchPeek, onPress: @escaping () -> Void = {},
                       onSong: @escaping (SongPlayer, MusicCommand) -> Void = { _, _ in },
                       onOpenSong: @escaping (SongPlayer) -> Void = { _ in }) throws -> (NotchHostingView, FloatingPanel) {
        let model = HubModel(defaults: try suite())
        let content = NotchButton.Content()
        content.placement = try placement()
        content.summary = Summary(model)
        content.snapshot = peek
        content.isOpen = true
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: onPress, onWait: {}, onSong: onSong, onOpenSong: onOpenSong))
        let panel = FloatingPanel(shadow: false)
        panel.setContentSize(try placement().windowFrame.size)
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -15_000, y: -15_000))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        host.synchronize()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        return (host, panel)
    }

    private func click(_ panel: FloatingPanel, x: CGFloat, below: CGFloat) throws {
        let point = CGPoint(x: x, y: panel.frame.height - 32 - below)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
    }

    @Test func theBlackShapeAndItsHitAreaFollowTheOpenLayout() throws {
        _ = NSApplication.shared
        let model = HubModel(defaults: try suite())
        defer { model.stop() }
        model.setSong(spotify)
        let peek = NotchPeek(model: model)
        let (host, panel) = try hover(peek)
        defer { panel.orderOut(nil); panel.contentView = nil }
        let rect = try #require(host.presentedPath).boundingBoxOfPath
        #expect(rect.size == CGSize(width: 360, height: 172))
        #expect(host.hitTest(CGPoint(x: rect.midX + 160, y: panel.frame.height - 100)) != nil)
        for x in [rect.midX - 175, rect.midX + 175] {
            #expect(host.hitTest(CGPoint(x: x, y: panel.frame.height - 100)) == nil)
        }
        host.rootView.content.isOpen = false
        host.synchronize()
        #expect(host.presentedPath?.boundingBoxOfPath.size == CGSize(width: 185, height: 32))
    }

    @Test func reopeningIntoANarrowerLayoutStartsWhereTheClosingOneIs() async throws {
        _ = NSApplication.shared
        let model = HubModel(defaults: try suite())
        defer { model.stop() }
        let (host, panel) = try hover(NotchPeek(model: model))
        defer { panel.orderOut(nil); panel.contentView = nil }
        func width() throws -> CGFloat { try #require(host.presentedPath).boundingBoxOfPath.width }
        #expect(try width() == 470)
        let content = host.rootView.content
        content.isOpen = false
        host.animate(speed: 0.2) {}
        // The animated width is known from the next frame on.
        repeat { try await Task.sleep(for: .milliseconds(5)) } while try width() > 400 || width() == 185
        let closing = try width()
        try #require(closing > 200)
        model.setSong(spotify)
        content.snapshot = NotchPeek(model: model)
        content.isOpen = true
        host.animate(speed: 0.2) {}
        try await Task.sleep(for: .milliseconds(12))
        #expect(abs(try width() - closing) < 15)
        host.synchronize()
        #expect(try width() == 360)
    }

    @Test func clicksBesideTheBlackShapeReachTheAppsBelow() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let model = HubModel(defaults: try suite())
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { true }, trackMouse: false)
        defer { presenter.refresh(summary: Summary(model), visible: false, screens: []); model.stop() }
        model.setSong(spotify)
        presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
        let window = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(window.contentView as? NotchHostingView)
        let camera = try #require(host.rootView.content.placement).frame
        host.onPointer?(CGPoint(x: camera.midX, y: camera.midY))
        for _ in 0..<200 where !host.rootView.content.settled { try await Task.sleep(for: .milliseconds(10)) }
        try #require(host.rootView.content.settled && !window.ignoresMouseEvents)
        // Inside the window, but beside the narrower music layout.
        let beside = CGPoint(x: camera.midX + 200, y: camera.minY - 60)
        try #require(window.frame.contains(beside))
        host.onPointer?(beside)
        #expect(host.rootView.content.isOpen && window.ignoresMouseEvents)
        host.onPointer?(CGPoint(x: camera.midX + 100, y: camera.minY - 60))
        #expect(host.rootView.content.isOpen && !window.ignoresMouseEvents)
    }

    @Test func fullViewButtonsWorkTheTitleOpensThePlayerAndTheRestThePanel() throws {
        _ = NSApplication.shared
        let model = HubModel(defaults: try suite())
        defer { model.stop() }
        model.setSong(spotify)
        var opened = 0, players = 0
        var sent = [MusicCommand]()
        let (host, panel) = try hover(NotchPeek(model: model), onPress: { opened += 1 }, onSong: { sent.append($1) },
                                      onOpenSong: { players += 1; #expect($0.song?.source == .spotify) })
        defer { panel.orderOut(nil); panel.contentView = nil }
        let middle = host.bounds.midX
        // Opposite corners of the 44 × 36 around each button, 107 below the camera.
        for x: CGFloat in [-88, 0, 88] {
            for corner: CGFloat in [-1, 1] { try click(panel, x: middle + x + corner * 21, below: 107 + corner * 17) }
        }
        #expect(sent == [.previous, .previous, .playPause, .playPause, .next, .next] && opened == 0 && players == 0)
        try click(panel, x: middle, below: 28)
        #expect(players == 1 && opened == 0)
        for (index, y) in [CGFloat(71), 107].enumerated() {
            try click(panel, x: middle + (y == 107 ? 44 : 0), below: y)
            #expect(opened == index + 1 && players == 1)
        }
        #expect(sent.count == 6 && !panel.isKeyWindow && !panel.canBecomeKey)
    }

    @Test func aDimmedButtonDoesNothing() throws {
        _ = NSApplication.shared
        let model = HubModel(defaults: try suite())
        defer { model.stop() }
        model.setSong(spotify.controls(false))
        var opened = 0
        var sent = 0
        let (host, panel) = try hover(NotchPeek(model: model), onPress: { opened += 1 }, onSong: { _, _ in sent += 1 })
        defer { panel.orderOut(nil); panel.contentView = nil }
        for x: CGFloat in [-88, 0, 88] { try click(panel, x: host.bounds.midX + x, below: 107) }
        #expect(sent == 0 && opened == 0)
    }

    @Test(arguments: [true, false])
    func aPlainSoundHasNoButtonsAndOpensItsAppIfThatIsKnown(known: Bool) throws {
        _ = NSApplication.shared
        let model = HubModel(defaults: try suite())
        defer { model.stop() }
        model.setSound(known ? brave : SoundApp(key: "web", name: "Web audio", path: "", pid: brave.pid))
        var opened = 0, apps = 0
        let (host, panel) = try hover(NotchPeek(model: model), onPress: { opened += 1 },
                                      onSong: { _, _ in Issue.record("There is nothing to press") },
                                      onOpenSong: { _ in apps += 1 })
        defer { panel.orderOut(nil); panel.contentView = nil }
        for x: CGFloat in [-130, 0, 130] { try click(panel, x: host.bounds.midX + x, below: 28) }
        #expect(opened == (known ? 0 : 3) && apps == (known ? 3 : 0))
    }

    @Test func stripButtonsStayInTheSamePlaceForEverySong() throws {
        guard #available(macOS 14.2, *) else { return }
        _ = NSApplication.shared
        for agents in [false, true] {
            let defaults = try suite()
            defaults.set(["codex"], forKey: "agentProviders")
            let model = HubModel(defaults: defaults)
            defer { model.stop() }
            if agents { agent(model, "one") } else { try job(model) }
            for title in ["Rain", "A Very Long Title That Has to Be Cut Before the Wave and the Buttons at the Right"] {
                model.setSong(MusicTrack(source: .appleMusic, title: title, artist: "", isPlaying: true, canControl: true))
                var sent = [MusicCommand]()
                var opened = 0, players = 0
                let peek = NotchPeek(model: model)
                let (host, panel) = try hover(peek, onPress: { opened += 1 }, onSong: { sent.append($1) },
                                              onOpenSong: { _ in players += 1 })
                defer { panel.orderOut(nil); panel.contentView = nil }
                let right = host.bounds.midX + 211 - (agents ? 7 : 12)
                let line = peek.height - 12 - 10 - 7 - 14
                for x: CGFloat in [84, 49, 14] {
                    for corner: CGFloat in [-1, 1] { try click(panel, x: right - x + corner * 13, below: line + corner * 13) }
                }
                #expect(sent == [.previous, .previous, .playPause, .playPause, .next, .next] && opened == 0 && players == 0)
                try click(panel, x: host.bounds.midX - 100, below: line)
                #expect(opened == 0 && players == 1 && sent.count == 6)
            }
        }
    }

    // MARK: Cover

    @Test func coversKeepTheirOwnShape() {
        let video = SongCover(data: MadeUpCover.video)!, album = SongCover(data: MadeUpCover.plain(0xE03030))!
        let tall = SongCover(data: MadeUpCover.plain(0xE03030, width: 200, height: 400))!
        let box = CGSize(width: 64, height: 40)
        #expect(SongArtwork.size(video, in: box).width == 64 && abs(SongArtwork.size(video, in: box).height - 36) < 0.6)
        #expect(SongArtwork.size(album, in: box) == CGSize(width: 40, height: 40))
        #expect(SongArtwork.size(tall, in: box) == CGSize(width: 20, height: 40))
        #expect(SongArtwork.size(nil, in: box) == CGSize(width: 40, height: 40))
    }

    // MARK: The clicked panel

    @Test func thePanelKeepsItsWidthAndGrowsWithLargerText() throws {
        _ = NSApplication.shared
        let model = HubModel(defaults: try suite(["hasLaunched"]))
        defer { model.stop() }
        func height(_ size: DynamicTypeSize) -> CGFloat {
            let host = NSHostingView(rootView: ActivityPanel(model: model, limit: CGSize(width: 360, height: 900),
                close: {}, solid: true).environment(\.dynamicTypeSize, size))
            #expect(host.fittingSize.width == 360)
            return host.fittingSize.height
        }
        let empty = height(.large)
        model.setSong(spotify)
        let song = height(.large)
        #expect(song > empty && height(.accessibility3) > song)
        // Every song takes the same space, whatever is known about it.
        for other in [spotify.controls(false),
                      MusicTrack(source: .spotify, title: String(repeating: "Long ", count: 40), artist: "", isPlaying: false, canControl: true)] {
            model.setSong(other)
            #expect(height(.large) == song)
        }
    }
}
