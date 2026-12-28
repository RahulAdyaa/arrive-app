import ArriveIPC
import Foundation
import Testing
@testable import Arrive

/// Answers only when told to, or with `songs` at once.
@MainActor private final class AsidePlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var songs: [NowPlayingItem]? = []
    var waits = false
    var pictures: [pid_t: NowPlayingPicture] = [:]
    private(set) var asked = [String]()
    private(set) var covers = [String]()
    private(set) var plainCovers = 0
    private(set) var sent = 0
    private var waiting = [CheckedContinuation<[NowPlayingItem]?, Never>]()
    func start() {}
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) { sent += 1 }
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) { plainCovers += 1 }
    func cover(of bundleID: String, pid: pid_t, _ reply: @escaping (NowPlayingPicture) -> Void) {
        covers.append("\(bundleID) \(pid)")
        if let picture = pictures[pid] { reply(picture) }
    }
    func songs(of bundleID: String) async -> [NowPlayingItem]? {
        asked.append(bundleID)
        guard waits else { return songs }
        return await withCheckedContinuation { waiting.append($0) }
    }
    /// The oldest question first.
    func answer(_ songs: [NowPlayingItem]?) { waiting.removeFirst().resume(returning: songs) }
}

/// macOS picked another player than the one that is heard.
@MainActor struct HeardSongTests {
    private let chrome = SoundApp(key: "com.google.Chrome", name: "Chrome", path: "", pid: 42)
    private let brave = SoundApp(key: "com.brave.Browser", name: "Brave", path: "", pid: 70)

    private func item(_ title: String? = "Ours", _ app: String = "com.google.Chrome", pid: Int = 42, playing: Bool = true,
                      _ more: [String: Any] = [:]) throws -> NowPlayingItem {
        var raw: [String: Any] = ["bundleIdentifier": app, "processIdentifier": pid, "playing": playing, "artist": "North Window",
                                  "durationMicros": 200e6, "elapsedTimeMicros": 30e6,
                                  "timestampEpochMicros": (Date.now.timeIntervalSince1970 * 1e6).rounded(.down),
                                  "supportedCommands": [0, 1, 4, 5].map { ["id": $0, "enabled": true] as [String: Any] }]
        raw["title"] = title
        raw.merge(more) { _, new in new }
        return try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: raw)))
    }
    private func rival() throws -> NowPlayingItem { try item("Paused", brave.key, pid: 70, playing: false) }

    /// The cards alone, with the sound's real processes.
    @MainActor private final class Room {
        let player = AsidePlayer()
        let input = PermissionInput()
        let monitor: SoundMonitor
        let cards: NowPlayingCards
        var sound: SoundApp? { didSet { update() } }
        var song: MusicTrack? { didSet { update() } }

        init(every: Duration = .milliseconds(60), again: Duration = .milliseconds(20), seldom: Duration = .milliseconds(60)) {
            monitor = SoundMonitor(input: input)
            cards = NowPlayingCards(provider: player, askEvery: every, askAgain: again, askSeldom: seldom, lookup: { ($0, "") })
            monitor.enable()
            cards.onChange = { [weak self] in self?.update() }
            cards.listen(true)
        }
        func update() { cards.update(sound: sound, song: song, monitor: monitor) }
        func hear(_ app: SoundApp, pids: [pid_t]? = nil) {
            input.snapshot?((pids ?? [app.pid]).enumerated().map { SoundClient(app: app, object: UInt32($0 + 1), pid: $1, route: 1) })
            sound = app
        }
        func close() { cards.listen(false); monitor.disable() }
    }

    private func wait(_ what: String = "", _ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done(), "\(what)", sourceLocation: sourceLocation)
    }
    private func pause(_ ms: Int = 200) async throws { try await Task.sleep(for: .milliseconds(ms)) }

    @Test func theHeardSongIsShownWithoutButtons() async throws {
        let room = Room()
        defer { room.close() }
        room.player.songs = [try item()]
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.cards.card != nil }
        let card = try #require(room.cards.card)
        #expect(card.title == "Ours" && card.artist == "North Window" && card.playing && card.elsewhere && card.action == nil)
        #expect(room.cards.app == chrome && room.cards.playback.skips == nil && room.player.asked.first == chrome.key)
        #expect(abs(try #require(room.cards.playback.time).position(at: .now) - 30) < 1)
        let view = SongPlayer(sound: chrome, card: card)
        #expect(!view.hasButtons && view.isSong && ![MusicCommand.previous, .playPause, .next].contains(where: view.can))
        // The buttons are back with macOS's pick, and only then is one sent.
        room.player.onChange?(try item())
        let back = try #require(room.cards.card)
        #expect(back.title == "Ours" && !back.elsewhere && SongPlayer(sound: chrome, card: back).hasButtons)
        room.cards.perform(.playPause, try #require(back.action))
        room.cards.perform(.next, try #require(room.cards.playback.skips?.token))
        #expect(room.player.sent == 2)
    }

    @Test func nothingIsAskedWhileThePickIsHeard() async throws {
        let room = Room()
        defer { room.close() }
        room.player.onChange?(try item())
        room.hear(chrome)
        try await pause()
        #expect(room.player.asked.isEmpty && room.cards.card?.action != nil)
        // A missing pick counts as another one.
        room.player.onChange?(nil)
        try await wait { room.player.asked.count > 1 }
    }

    @Test func itAsksAtOnceAndThenEveryThreeSeconds() async throws {
        let room = Room(every: .milliseconds(300))
        defer { room.close() }
        room.player.songs = [try item()]
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.player.asked.count == 1 }
        try await pause(150)
        #expect(room.player.asked.count == 1)
        try await wait { room.player.asked.count == 3 }
        // Other updates don't ask again.
        for _ in 0..<5 { room.update() }
        #expect(room.player.asked.count == 3)
        let normal = NowPlayingCards(provider: AsidePlayer())
        #expect(Mirror(reflecting: normal).children.first { $0.label == "askEvery" }?.value as? Duration == .seconds(3))
    }

    /// Five misses in a row, then it asks less often until something changes.
    @Test func afterFiveEmptyAnswersItAsksSeldomUntilAChange() async throws {
        let room = Room(every: .milliseconds(30), seldom: .seconds(60))
        defer { room.close() }
        let normal = NowPlayingCards(provider: AsidePlayer())
        #expect(Mirror(reflecting: normal).children.first { $0.label == "askSeldom" }?.value as? Duration == .seconds(10))
        let picked = try rival()
        room.player.onChange?(picked)
        room.hear(chrome)
        func quietAfter(_ count: Int) async throws {
            try await wait("\(count)") { room.player.asked.count == count }
            try await pause(250)
            #expect(room.player.asked.count == count)
        }
        try await quietAfter(5)
        // The same song of the other player, a moment later, is no change.
        room.player.onChange?(try item("Paused", brave.key, pid: 70, playing: false, ["elapsedTimeMicros": 31e6]))
        try await quietAfter(5)
        // Another song there.
        room.player.onChange?(try item("Skipped", brave.key, pid: 70, playing: false))
        try await quietAfter(10)
        // Nothing picked at all, another app that is heard, and the sound back after a silence.
        room.player.onChange?(nil)
        try await quietAfter(15)
        room.hear(SoundApp(key: "org.example.Radio", name: "Radio", path: "", pid: 80))
        try await quietAfter(20)
        room.sound = nil
        room.hear(chrome)
        try await quietAfter(25)
        // An answer in between starts the count again, and a found song is followed closely.
        room.player.songs = [try item()]
        room.player.onChange?(picked)
        try await wait { room.player.asked.count > 35 }
        #expect(room.cards.card?.title == "Ours")
    }

    @Test(arguments: ["agrees", "native", "silence", "other", "off"])
    func askingStopsAndALateAnswerIsDropped(_ reason: String) async throws {
        let room = Room()
        defer { room.close() }
        room.player.waits = true
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.player.asked.count == 1 }
        switch reason {
        case "agrees": room.player.onChange?(try item("Picked"))
        case "native": room.song = MusicTrack(source: .spotify, title: "Native", artist: "", isPlaying: true, canControl: true)
        case "silence": room.sound = nil
        case "other": room.hear(SoundApp(key: "org.example.Radio", name: "Radio", path: "", pid: 80))
        default: room.cards.listen(false)
        }
        let before = room.cards.card
        room.player.answer([try item("Late")])
        try await pause()
        #expect(room.cards.card == before && room.cards.card?.title != "Late")
        #expect(before?.title == (reason == "agrees" ? "Picked" : nil))
        #expect(room.player.asked.filter { $0 == chrome.key }.count == 1)
        #expect(room.player.asked.contains("org.example.Radio") == (reason == "other"))
    }

    @Test func anAnswerFromBeforeASilenceIsDropped() async throws {
        let room = Room()
        defer { room.close() }
        room.player.waits = true
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.player.asked.count == 1 }
        room.sound = nil
        room.sound = chrome
        try await wait { room.player.asked.count == 2 }
        room.player.answer([try item("Late")])
        try await pause(100)
        #expect(room.cards.card == nil)
        room.player.answer([try item("New")])
        try await wait { room.cards.card?.title == "New" }
        try await wait { room.player.asked.count == 3 }
        room.player.answer(nil)
    }

    @Test func aHeardSongThatPausesGoesLikeAnyOther() async throws {
        let room = Room()
        defer { room.close() }
        room.player.songs = [try item()]
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.cards.card != nil }
        room.player.songs = [try item(playing: false)]
        var paused = false
        room.cards.onChange = { room.update(); paused = paused || room.cards.card?.playing == false }
        try await wait { room.cards.card == nil }
        #expect(!paused)
    }

    @Test func aPlayerWithoutCommandsGetsItsRowBackToo() async throws {
        let room = Room()
        defer { room.close() }
        let plain = try item("Ours", playing: true, ["supportedCommands": [[String: Any]]()])
        room.player.songs = [plain]
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.cards.card?.elsewhere == true }
        room.player.onChange?(plain)
        #expect(room.cards.card?.title == "Ours" && room.cards.card?.elsewhere == false)
    }

    @Test func onlyTheHeardProcessPlayingWithATitleCounts() async throws {
        let room = Room()
        defer { room.close() }
        room.player.onChange?(try rival())
        room.hear(chrome)
        // Two processes of one browser. Only 42 is heard.
        for wrong in [[try item(pid: 43)], [try item(playing: false)], [try item(nil)], [], nil,
                      [try item("Ours", "org.other.App")], [try item(), try item("Twice")]] as [[NowPlayingItem]?] {
            room.player.songs = wrong
            let count = room.player.asked.count
            try await wait { room.player.asked.count > count + 2 }
            #expect(room.cards.card == nil && room.cards.playback.time == nil)
        }
        room.player.songs = [try item("Other window", pid: 43), try item(), try item("Third", pid: 44, playing: false)]
        try await wait { room.cards.card != nil }
        #expect(room.cards.card?.title == "Ours")
        // The sound moves to the other process, so its song counts.
        room.hear(chrome, pids: [42, 43])
        try await wait { room.cards.card == nil }
        #expect(room.cards.card == nil)
    }

    @Test func aWebAppIsNamedByItsOwnProcess() async throws {
        let web = SoundApp(key: "web", name: "Web", path: "", pid: 50)
        let room = Room()
        defer { room.close() }
        let parent = ["parentApplicationBundleIdentifier": "com.apple.Safari"]
        room.player.songs = [try item("Other", "com.apple.WebKit.GPU", pid: 51, parent), try item("Page", "com.apple.WebKit.GPU", pid: 50, parent)]
        room.player.onChange?(try rival())
        room.hear(web)
        try await wait { room.cards.card != nil }
        #expect(room.cards.card?.title == "Page" && room.cards.app?.name == "com.apple.Safari")
        #expect(room.player.asked.first == "com.apple.WebKit.GPU")
    }

    @Test(arguments: ["", "radio", "--now", "a b.c", "a..b", "a.b.", "-a.b", "a.b\n", "a_b.c", "com.spotify.client", "com.apple.Music"])
    func aBadOrNativeBundleIDIsNeverAsked(_ key: String) async throws {
        let room = Room()
        defer { room.close() }
        room.player.onChange?(try rival())
        room.hear(SoundApp(key: key, name: "App", path: "", pid: 42))
        try await pause(150)
        #expect(room.player.asked.isEmpty && room.cards.card == nil)
    }

    @Test func oneMissingAnswerKeepsTheSongAndTwoEndIt() async throws {
        let room = Room(every: .milliseconds(100), again: .milliseconds(100))
        defer { room.close() }
        room.player.songs = [try item()]
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.cards.card != nil }
        var titles = [String?]()
        room.cards.onChange = { room.update(); titles.append(room.cards.card?.title) }
        room.player.songs = nil
        var count = room.player.asked.count
        try await wait { room.player.asked.count > count }
        room.player.songs = [try item("Next")]
        try await wait { room.cards.card?.title == "Next" }
        #expect(!titles.contains(nil))
        room.player.songs = []
        count = room.player.asked.count
        try await wait { room.cards.card == nil }
        #expect(room.player.asked.count >= count + 2)
    }

    @Test func theCoverIsAskedOncePerSongFromTheHeardProcess() async throws {
        let room = Room()
        defer { room.close() }
        let cover = try #require(SongCover(data: MadeUpCover.plain(0x3080F0)))
        room.player.songs = [try item()]
        room.player.pictures[42] = (try item(), cover)
        room.player.onChange?(try rival())
        room.hear(chrome)
        try await wait { room.cards.covers.cover == cover }
        let polls = room.player.asked.count
        try await wait { room.player.asked.count > polls + 5 }
        #expect(room.player.covers == ["com.google.Chrome 42"] && room.player.plainCovers == 0)
        // Nor again when macOS changes its mind twice.
        room.player.onChange?(try item())
        #expect(room.cards.covers.cover == cover)
        room.player.onChange?(try rival())
        try await wait { room.cards.card?.elsewhere == true }
        #expect(room.cards.covers.cover == cover)
        try await pause(1000)
        #expect(room.player.covers.count == 1 && room.player.plainCovers == 0)
    }

    /// Through the model, as the notch sees it.
    @Test func theSongNeverFlickersAtEitherChange() async throws {
        guard #available(macOS 14.2, *) else { return }
        let name = "HeardSong-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        for key in ["hasLaunched", "showMusic", "showAnySound", "showNowPlaying"] { defaults.set(true, forKey: key) }
        let player = AsidePlayer(), input = PermissionInput()
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: input), nowPlaying: player)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        let cover = try #require(SongCover(data: MadeUpCover.plain(0x3080F0)))
        // One song that plays on. A new one each time would say "30 seconds,
        // now" again, and after three seconds that is a song started again.
        let ours = try item()
        player.pictures[42] = (ours, cover)
        player.songs = [ours]
        player.onChange?(try rival())
        input.snapshot?([SoundClient(app: chrome, object: 1, pid: 42, route: 1)])
        model.setSound(chrome)
        try await wait { model.player?.cover == cover }
        let time = try #require(model.player?.time)
        for _ in 0..<3 {
            for (pick, buttons) in [(ours, true), (try rival(), false)] {
                player.onChange?(pick)
                // From the first moment on.
                for _ in 0..<20 {
                    let shown = try #require(model.player)
                    #expect(shown.title == "Ours" && shown.cover == cover && shown.isPlaying)
                    #expect(abs(try #require(shown.time).position(at: .now) - time.position(at: .now)) < 1)
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(model.player?.hasButtons == buttons && model.player?.held == false)
            }
        }
        let shown = try #require(model.player)
        for command in [MusicCommand.previous, .playPause, .next] { model.press(command, on: shown) }
        #expect(player.sent == 0)
    }
}
