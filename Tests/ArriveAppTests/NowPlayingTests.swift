import AppKit
import ArriveIPC
import Foundation
import Testing
@testable import Arrive

@MainActor private final class PlayerStub: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var starts = 0
    var stops = 0
    var sent: [NowPlayingItem] = []
    func start() { starts += 1 }
    func stop() { stops += 1 }
    var skipped: [(MusicCommand, NowPlayingItem)] = []
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {
        if command == .playPause { sent.append(item) } else { skipped.append((command, item)) }
    }
}

@MainActor struct NowPlayingTests {
    private let brave = SoundApp(key: "com.brave.Browser", name: "Brave", path: "", pid: 42)

    private func item(_ changes: [String: Any] = [:]) throws -> NowPlayingItem {
        var data: [String: Any] = [
            "bundleIdentifier": brave.key, "processIdentifier": 42, "playing": true,
            "title": "Demo", "artist": "Example", "contentItemIdentifier": "1",
            "supportedCommands": [["id": 0, "enabled": true], ["id": 1, "enabled": true]]
        ]
        data.merge(changes) { _, new in new }
        let encoded = try JSONSerialization.data(withJSONObject: data)
        return try #require(try NowPlayingDecoder.snapshot(encoded))
    }

    @Test func diffClearsRemovedFieldsAndAcceptsOnlyExplicitCommands() throws {
        var decoder = NowPlayingDecoder()
        func next(_ data: String) throws -> NowPlayingItem? { try decoder.stream(Data(data.utf8)) }
        let partial = #"{"type":"data","diff":true,"payload":{"title":null,"playing":false}}"#
        #expect(throws: (any Error).self) { try next(partial) }
        let full = try #require(try next(#"{"type":"data","diff":false,"payload":{"processIdentifier":42,"bundleIdentifier":"com.brave.Browser","title":"Fixture","playing":true,"other":false,"contentItemIdentifier":"99","supportedCommands":[{"id":1,"enabled":true},{"id":2,"enabled":true}]}}"#))
        #expect(full.title == "Fixture" && full.command == 1)
        let paused = try #require(try next(partial))
        #expect(paused.title == nil && !paused.playing && paused.command == nil)
        let resume = try #require(try next(#"{"type":"data","diff":true,"payload":{"supportedCommands":[{"id":0,"enabled":true}]}}"#))
        #expect(resume.command == 0 && resume.title == nil)
        #expect(try next(#"{"type":"data","diff":false,"payload":{}}"#) == nil)
        #expect(try next(partial) == nil)
        #expect(try NowPlayingDecoder.snapshot(Data("null".utf8)) == nil)
        #expect(try NowPlayingDecoder.snapshot(Data(#"{"bundleIdentifier":"demo","processIdentifier":true,"playing":1}"#.utf8)) == nil)
        #expect(throws: (any Error).self) { try decoder.stream(Data(repeating: 32, count: 65_537)) }
        for invalid in [#"{"id":true,"enabled":true}"#, #"{"id":1,"enabled":1}"#,
                        #"{"id":2,"enabled":true}"#, #"{"id":1,"enabled":false}"#] {
            let command = try JSONSerialization.jsonObject(with: Data(invalid.utf8))
            #expect(try item(["supportedCommands": [command]]).command == nil)
        }
    }

    @Test func labelsIdentityAndCommandAreIndependent() throws {
        let initial = try item()
        #expect(try initial.permits(item(["uniqueIdentifier": 9, "contentItemIdentifier": "2"])))
        for change: [String: Any] in [["processIdentifier": 43], ["bundleIdentifier": "another"],
              ["parentApplicationBundleIdentifier": "different"], ["title": "Replacement"],
              ["artist": "Another"], ["album": "Another"], ["isAdvertisement": true],
              ["playing": false], ["supportedCommands": []]] {
            #expect(try !initial.permits(item(change)))
        }
        let cleaned = try item(["title": "https://invalid.example", "artist": "a\u{202e}b"])
        #expect(cleaned.title == nil && cleaned.artist == nil)
        let fallback = try item(["title": NSNull()])
        #expect(fallback.title == nil && fallback.command == 1)
        #expect(try !fallback.permits(item(["title": NSNull(), "contentItemIdentifier": "2"])))
        #expect(try item(["title": NSNull(), "contentItemIdentifier": NSNull()]).command == nil)
    }

    private let skips = [["id": 0, "enabled": true], ["id": 1, "enabled": true],
                         ["id": 4, "enabled": true], ["id": 5, "enabled": true]]

    private func timed(_ elapsed: Double, _ changes: [String: Any] = [:]) throws -> NowPlayingItem {
        let time: [String: Any] = ["durationMicros": 200e6, "elapsedTimeMicros": elapsed * 1e6,
                                   "timestampEpochMicros": (Date.now.timeIntervalSince1970 * 1e6).rounded(.down)]
        return try item(time.merging(changes) { _, new in new })
    }

    @Test func streamCarriesTheTimeButNeverInTheIdentity() throws {
        var decoder = NowPlayingDecoder()
        func next(_ diff: Bool, _ payload: [String: Any]) throws -> NowPlayingItem {
            let data = try JSONSerialization.data(withJSONObject: ["type": "data", "diff": diff, "payload": payload] as [String: Any])
            return try #require(try decoder.stream(data))
        }
        let stamp = (Date.now.timeIntervalSince1970 * 1e6).rounded(.down)
        let first = try next(false, ["bundleIdentifier": brave.key, "processIdentifier": 42, "playing": true, "title": "Demo",
                                     "durationMicros": 200e6, "elapsedTimeMicros": 30e6, "timestampEpochMicros": stamp,
                                     "playbackRate": 1, "supportedCommands": skips])
        #expect(abs(try #require(first.time).position(at: .now) - 30) < 0.5)
        // The same reading stays the same while something else changes.
        let album = try next(true, ["isAdvertisement": false])
        #expect(album == first)
        let jump = try next(true, ["elapsedTimeMicros": 90e6, "timestampEpochMicros": stamp + 1000])
        #expect(abs(try #require(jump.time).position(at: .now) - 90) < 0.5)
        #expect(jump != first && jump.sameItem(as: first) && first.permits(jump) && first.permits(jump, .next))
        let live = try next(true, ["durationMicros": NSNull()])
        #expect(live.time == nil && first.permits(live))
    }

    @Test func backAndForwardNeedAnEnabledCommand() throws {
        let full = try item(["supportedCommands": skips])
        #expect(full.permits(full, .previous) && full.permits(full, .next))
        // Pausing meanwhile doesn't matter. Another song or player does.
        #expect(try full.permits(item(["supportedCommands": skips, "playing": false]), .next))
        for change: [String: Any] in [["title": "Other"], ["processIdentifier": 43], ["isAdvertisement": true],
                                      ["supportedCommands": Array(skips.prefix(2))]] {
            let changes = ["supportedCommands": skips].merging(change) { _, new in new }
            #expect(try !full.permits(item(changes), .next) && !full.permits(item(changes), .previous))
        }
        for invalid: [[String: Any]] in [[["id": 4, "enabled": false]], [["id": 4, "enabled": 1]], [["id": 4]],
                                         [["id": 4, "enabled": true], ["id": 4, "enabled": true]], [["id": 5, "enabled": true]]] {
            let one = try item(["supportedCommands": invalid])
            #expect(!one.permits(one, .next))
        }
        let nameless = try item(["title": NSNull(), "contentItemIdentifier": NSNull(), "supportedCommands": skips])
        #expect(!nameless.permits(nameless, .next))
    }

    @Test func timeNeverChangesAButton() throws {
        let provider = PlayerStub(), monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider)
        cards.listen(true)
        defer { cards.listen(false) }
        func report(_ item: NowPlayingItem) {
            provider.onChange?(item)
            cards.update(sound: brave, song: nil, monitor: monitor)
        }
        report(try timed(30, ["supportedCommands": skips]))
        let first = cards.playback
        #expect(first.time != nil && first.skips?.back == true && first.skips?.forward == true)
        report(try timed(30.6, ["supportedCommands": skips]))
        #expect(cards.playback == first)
        report(try timed(90, ["supportedCommands": skips]))
        #expect(cards.playback.time != first.time)
        #expect(cards.playback.card == first.card && cards.playback.skips == first.skips)
        report(try timed(90, ["supportedCommands": skips, "playing": false]))
        #expect(cards.playback.card != first.card && cards.playback.skips == first.skips)
        #expect(cards.playback.time?.speed == 0)
    }

    @Test func theWaitAfterALateTitlePublishesOnce() async throws {
        let provider = PlayerStub(), monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider, titleWait: .milliseconds(120))
        var published = 0
        cards.onChange = { [unowned cards] in
            published += 1
            cards.update(sound: brave, song: nil, monitor: monitor)
        }
        defer { cards.listen(false) }
        func start(_ title: String) throws {
            cards.listen(true)
            provider.onChange?(try timed(90))
            provider.onChange?(try timed(90, ["title": title]))
            #expect(cards.playback.card?.title == title && cards.playback.time == nil)
            published = 0
        }
        // Nothing new comes: the running time is back, once.
        try start("Late")
        for _ in 0..<300 where published == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let time = try #require(cards.playback.time)
        #expect(published == 1 && abs(time.position(at: .now) - 90) < 2)
        try await Task.sleep(for: .milliseconds(200))
        #expect(published == 1)
        // A new reading ends the wait.
        cards.listen(false)
        try start("Skipped")
        provider.onChange?(try timed(5, ["title": "Skipped"]))
        #expect(published == 1 && cards.playback.time != nil)
        try await Task.sleep(for: .milliseconds(250))
        #expect(published == 1)
        // So does turning it off.
        cards.listen(false)
        try start("Off")
        cards.listen(false)
        try await Task.sleep(for: .milliseconds(250))
        #expect(published == 0 && cards.playback.time == nil)
    }

    @Test func aStaleBackOrForwardIsNeverSent() throws {
        let provider = PlayerStub(), monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider)
        cards.listen(true)
        defer { cards.listen(false) }
        func report(_ item: NowPlayingItem) {
            provider.onChange?(item)
            cards.update(sound: brave, song: nil, monitor: monitor)
        }
        let first = try item(["supportedCommands": skips])
        report(first)
        let token = try #require(cards.playback.skips?.token)
        cards.perform(.next, token)
        cards.perform(.previous, token)
        #expect(provider.skipped.map(\.0) == [.next, .previous] && provider.sent.isEmpty)
        // The next song is there, but the view hasn't caught up yet.
        provider.onChange?(try item(["title": "Second", "supportedCommands": skips]))
        cards.perform(.next, token)
        cards.update(sound: brave, song: nil, monitor: monitor)
        cards.perform(.next, token)
        #expect(provider.skipped.count == 2)
        // The last song of a list has no forward.
        report(try item(["title": "Last", "supportedCommands": Array(skips.prefix(2)) + [skips[3]]]))
        let last = try #require(cards.playback.skips)
        #expect(last.back && !last.forward && last.token != token)
        cards.perform(.next, last.token)
        #expect(provider.skipped.count == 2)
        report(try item(["title": "Alone"]))
        #expect(cards.playback.skips == nil)
        cards.listen(false)
        cards.perform(.previous, last.token)
        #expect(provider.skipped.count == 2)
    }

    @Test func otherSourcesGetTimeAndButtonsOnlyForTheirOwnSong() throws {
        let provider = PlayerStub(), monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider)
        cards.listen(true)
        defer { cards.listen(false) }
        func report(_ item: NowPlayingItem, for song: MusicTrack) {
            provider.onChange?(item)
            cards.update(sound: nil, song: song, monitor: monitor)
        }
        func track(_ source: MusicSource, _ title: String = "Demo") -> MusicTrack {
            MusicTrack(source: source, title: title, artist: "Example", isPlaying: true, canControl: true)
        }
        let video = track(.browser(.youtube))
        let reported = try timed(30, ["bundleIdentifier": "com.google.Chrome", "supportedCommands": skips])
        report(reported, for: video)
        #expect(cards.playback.time != nil && cards.playback.card == nil)
        let token = try #require(cards.playback.skips?.token)
        cards.perform(.next, token)
        #expect(provider.skipped.count == 1 && provider.sent.isEmpty)
        // Another tab, another player.
        report(reported, for: track(.browser(.youtube), "Another"))
        #expect(cards.playback.time == nil && cards.playback.skips == nil)
        report(try timed(30, ["supportedCommands": skips]), for: video)
        #expect(cards.playback.time == nil && cards.playback.skips == nil)
        // Spotify and Apple Music have their own commands, and may not even
        // be the player that macOS would send to.
        for (index, source) in MusicSource.native.enumerated() {
            report(try timed(40 + Double(index), ["bundleIdentifier": source.bundleID, "supportedCommands": skips]), for: track(source))
            #expect(cards.playback.time != nil && cards.playback.skips == nil)
            report(reported, for: track(source))
            #expect(cards.playback.time == nil && cards.playback.skips == nil)
        }
    }

    @Test func theReaderRunsOnlyWhileThereIsSomethingToRead() async throws {
        guard #available(macOS 14.2, *) else { return }
        let name = "ArriveReader-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(true, forKey: "showAnySound")
        defaults.set(true, forKey: "showNowPlaying")
        let provider = PlayerStub()
        let input = PermissionInput()
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: input), nowPlaying: provider,
                             readerRest: .milliseconds(150))
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        #expect(provider.starts == 0)
        let client = SoundClient(app: brave, object: 1, pid: 43, route: 1)
        input.snapshot?([client])
        #expect(provider.starts == 1) // With the sound, long before its card.
        input.snapshot?([])
        input.snapshot?([client]) // A short gap between two songs.
        try await Task.sleep(for: .milliseconds(300))
        #expect(provider.starts == 1 && provider.stops == 0)
        input.snapshot?([])
        #expect(provider.stops == 0)
        for _ in 0..<100 where provider.stops == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(provider.stops == 1)
        // Spotify may play elsewhere. Its cover and time still come from here.
        model.setSong(MusicTrack(source: .spotify, title: "Demo", artist: "Example", isPlaying: true, canControl: true))
        #expect(provider.starts == 2)
    }

    @Test func existingProfileOptsInAndOnlyAudibleWinnerCanControl() throws {
        guard #available(macOS 14.2, *) else { return }
        let name = "ArriveNowPlaying-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(true, forKey: "showAnySound")
        let provider = PlayerStub()
        let input = PermissionInput()
        let meter = SoundMonitor(input: input)
        let model = HubModel(defaults: defaults, soundMonitor: meter, nowPlaying: provider)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        #expect(!model.showNowPlaying && model.offersNowPlaying && provider.starts == 0)
        model.requestNowPlaying()
        model.requestNowPlaying()
        #expect(provider.starts == 0 && model.showNowPlaying && !model.offersNowPlaying)
        let track = try item()
        let client = SoundClient(app: brave, object: 1, pid: 43, route: 1)
        input.snapshot?([client])
        #expect(provider.starts == 1)
        provider.onChange?(track)
        let group = SoundGroup(app: brave, clients: [client])
        meter.accept([SoundReading(group: group, windows: 1 << 21, levels: nil, access: .noEvidence)])
        #expect(model.displaySound == nil && model.nowPlayingCard == nil)
        meter.accept([SoundReading(group: group, windows: (1 << 21) - 1, levels: nil, access: .receiving)])
        let token = try #require(model.nowPlayingCard?.action)
        #expect(model.displaySound == brave && model.nowPlayingCard?.title == "Demo")
        model.controlNowPlaying(token)
        #expect(provider.sent == [track] && model.nowPlayingCard?.playing == true)
        provider.onChange?(try item(["playing": false, "contentItemIdentifier": "2"]))
        let play = try #require(model.nowPlayingCard?.action)
        #expect(token != play)
        model.setSound(nil)
        #expect(model.sound == nil && model.displaySound == brave && model.nowPlayingCard?.playing == false)
        model.controlNowPlaying(token)
        provider.onChange?(try item(["bundleIdentifier": "com.spotify.client", "processIdentifier": 70]))
        model.controlNowPlaying(play)
        #expect(provider.sent.count == 1 && model.nowPlayingCard == nil && model.displaySound == nil)
        model.setSound(brave)
        #expect(model.displaySound == brave && model.nowPlayingCard == nil)
        provider.onChange?(track)
        provider.onChange?(nil)
        #expect(model.displaySound == brave && model.nowPlayingCard == nil && meter.active)
        model.willSleep()
        #expect(provider.stops == 1)
        model.didWake()
        input.snapshot?([client])
        model.setSoundDisplay(available: false)
        #expect(provider.starts == 2 && provider.stops == 2)
        model.setSoundDisplay(available: true)
        input.snapshot?([client])
        model.toggleNowPlaying()
        #expect(provider.stops == 3 && !model.showNowPlaying && !model.offersNowPlaying)
        #expect(meter.active && input.starts == 3)
        model.requestNowPlaying()
        #expect(!model.showNowPlaying)
        model.toggleNowPlaying()
        model.toggleAnySound()
        #expect(provider.stops == 4 && !meter.active)
    }

    @Test func onlyANewPositionIsPublished() async throws {
        guard #available(macOS 14.2, *) else { return }
        let name = "ArriveSongTime-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(true, forKey: "showAnySound")
        defaults.set(true, forKey: "showNowPlaying")
        let provider = PlayerStub()
        let model = HubModel(defaults: defaults, soundMonitor: SoundMonitor(input: PermissionInput()), nowPlaying: provider)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        model.setSound(brave)
        provider.onChange?(try timed(30, ["supportedCommands": skips]))
        // On a busy Mac the first publications can come late. They don't count.
        try await Task.sleep(for: .milliseconds(600))
        let token = try #require(model.songSkips?.token), time = try #require(model.songTime)
        var publications = 0
        model.onChange = { publications += 1 }
        provider.onChange?(try timed(30.7, ["supportedCommands": skips]))
        try await Task.sleep(for: .milliseconds(150))
        #expect(publications == 0 && model.songTime == time)
        provider.onChange?(try timed(120, ["supportedCommands": skips]))
        try await Task.sleep(for: .milliseconds(150))
        #expect(publications == 1 && model.songTime != time && model.songSkips?.token == token)
        model.skipSong(.next, token)
        #expect(provider.skipped.count == 1)
        model.toggleNowPlaying()
        #expect(model.songTime == nil && model.songSkips == nil)
        model.skipSong(.next, token)
        #expect(provider.skipped.count == 1)
    }

    @Test func directSourcesAndUnrelatedProcessesRemainPlain() throws {
        let provider = PlayerStub()
        let monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider)
        cards.listen(true)
        defer { cards.listen(false) }
        for bundle in ["com.spotify.client", "com.apple.Music"] {
            let source = SoundApp(key: bundle, name: "App", path: "", pid: brave.pid)
            provider.onChange?(try item(["bundleIdentifier": bundle]))
            cards.update(sound: source, song: nil, monitor: monitor)
            #expect(cards.card == nil)
        }
        provider.onChange?(try item(["processIdentifier": 1234]))
        cards.update(sound: brave, song: nil, monitor: monitor)
        #expect(cards.card == nil)
        provider.onChange?(try item(["bundleIdentifier": "com.google.Chrome"]))
        let chrome = SoundApp(key: "com.google.Chrome", name: "Chrome", path: "", pid: 42)
        let yt = MusicTrack(source: .browser(.youtube), title: "Video", artist: "Channel",
                            isPlaying: true, canControl: true)
        cards.update(sound: nil, song: yt, monitor: monitor)
        #expect(cards.card == nil)
        cards.update(sound: chrome, song: nil, monitor: monitor)
        #expect(cards.app == chrome && cards.card?.action != nil)
    }

    @Test func webKitRequiresUnambiguousProcessAndResolvedOwner() throws {
        let input = PermissionInput()
        let provider = PlayerStub()
        let monitor = SoundMonitor(input: input)
        let cards = NowPlayingCards(provider: provider, lookup: { id in
            id == "com.apple.Safari" ? ("Safari", "/Applications/Safari.app") : nil
        })
        monitor.enable()
        cards.listen(true)
        defer { cards.listen(false); monitor.disable() }
        let web = SoundApp(key: "web", name: "Web audio", path: "", pid: 42)
        let client = SoundClient(app: web, object: 1, pid: 42, route: 1)
        input.snapshot?([client])
        provider.onChange?(try item(["bundleIdentifier": "com.apple.WebKit.GPU",
                                     "parentApplicationBundleIdentifier": "com.apple.Safari"]))
        cards.update(sound: web, song: nil, monitor: monitor)
        #expect(cards.app?.name == "Safari" && cards.card?.action != nil)
        monitor.outputsChanged = { [weak monitor] in
            if let monitor { cards.update(sound: web, song: nil, monitor: monitor) }
        }
        let both = [client, SoundClient(app: web, object: 2, pid: 66, route: 1)]
        input.snapshot?(both)
        #expect(cards.card == nil)
        input.snapshot?([client])
        #expect(cards.card?.action != nil)
        provider.onChange?(try item(["bundleIdentifier": "com.apple.WebKit.GPU", "playing": false,
                                     "parentApplicationBundleIdentifier": "com.apple.Safari"]))
        cards.update(sound: web, song: nil, monitor: monitor)
        input.snapshot?([])
        #expect(cards.card?.playing == false)
        // WebKit closed the client but the meter has not expired the old sound yet.
        provider.onChange?(try item(["bundleIdentifier": "com.apple.WebKit.GPU",
                                     "parentApplicationBundleIdentifier": "com.apple.Safari"]))
        cards.update(sound: web, song: nil, monitor: monitor)
        #expect(cards.app?.name == "Safari" && cards.card?.playing == true)
        provider.onChange?(try item(["bundleIdentifier": "com.apple.WebKit.GPU", "playing": false,
                                     "parentApplicationBundleIdentifier": "com.apple.Safari"]))
        cards.update(sound: web, song: nil, monitor: monitor)
        #expect(cards.card?.playing == false)
        input.snapshot?(both)
        #expect(cards.card == nil)
    }

    @Test(arguments: ["returned", "early resume", "silent", "different sound", "player", "process", "item"])
    func heldResumeKeepsTheHoverOnlyForTheSameItem(_ outcome: String) async throws {
        guard #available(macOS 14.2, *) else { return }
        let name = "ArriveResume-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(true, forKey: "showAnySound")
        defaults.set(true, forKey: "showNowPlaying")
        let provider = PlayerStub()
        let input = PermissionInput()
        let meter = SoundMonitor(input: input)
        let model = HubModel(defaults: defaults, soundMonitor: meter, nowPlaying: provider)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/" + name))
        defer {
            model.stop()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: paths.directory)
        }
        model.paths = paths
        model.setSoundDisplay(available: true)
        let track = try item()
        let paused = try item(["playing": false])
        let client = SoundClient(app: brave, object: 1, pid: 43, route: 1)
        let group = SoundGroup(app: brave, clients: [client])
        input.snapshot?([client])
        provider.onChange?(track)
        provider.onChange?(paused)
        provider.onChange?(track)
        #expect(model.displaySound == nil && model.nowPlayingCard == nil)

        meter.accept([SoundReading(group: group, windows: (1 << 21) - 1, levels: nil, access: .receiving)])
        let layout = NotchPeek(model: model).layout
        #expect(model.nowPlayingCard?.playing == true)
        provider.onChange?(paused)
        input.snapshot?([])
        if outcome != "early resume" { model.setSound(nil) }
        let play = try #require(model.nowPlayingCard?.action)
        var lostCard = false
        model.onChange = { [weak model] in
            guard let model else { return }
            let peek = NotchPeek(model: model, keeping: layout)
            if peek.player?.card == nil { lostCard = true }
        }
        model.controlNowPlaying(play)
        #expect(provider.sent == [paused])
        provider.onChange?(track)
        let peek = NotchPeek(model: model, keeping: layout)
        let pause = try #require(peek.player?.card?.action)
        if outcome == "early resume" {
            // Play reached the stream before the old sound expired.
            #expect(model.sound == brave)
            input.snapshot?([client])
            model.setSound(nil)
            #expect(NotchPeek(model: model, keeping: layout).player?.card?.action == pause)
        }
        #expect(peek.player?.sound == brave && peek.player?.isPlaying == true && pause != play)
        #expect(model.sound == nil)
        model.controlNowPlaying(play)
        #expect(provider.sent == [paused])
        try await Task.sleep(for: .milliseconds(80))
        #expect(!lostCard && model.nowPlayingCard?.action == pause)

        switch outcome {
        case "returned", "early resume":
            model.setSound(brave)
            #expect(model.sound == brave && model.nowPlayingCard?.action == pause && !lostCard)
            model.setSound(nil)
            #expect(model.displaySound == nil)
        case "silent":
            // Command availability changes must not restart the four-second wait.
            try await Task.sleep(for: .seconds(3))
            provider.onChange?(try item(["supportedCommands": []]))
            #expect(model.displaySound == brave && model.nowPlayingCard?.action == nil)
            try await Task.sleep(for: .milliseconds(1150))
            #expect(model.nowPlayingCard == nil && model.displaySound == nil)
            provider.onChange?(track)
            #expect(model.nowPlayingCard == nil)
        case "different sound":
            let other = SoundApp(key: "other", name: "Other", path: "", pid: 81)
            model.setSound(other)
            #expect(model.displaySound == other && model.nowPlayingCard == nil)
        default:
            let key = outcome == "player" ? "bundleIdentifier" : outcome == "process" ? "processIdentifier" : "title"
            let replacement: Any = outcome == "process" ? 79 : "Changed"
            provider.onChange?(try item([key: replacement]))
            #expect(model.displaySound == nil && model.nowPlayingCard == nil)
        }
    }

    @Test(arguments: [true, false])
    func earlyResumeDeadlineStartsAtPlayEvenWhileSoundRemains(_ continuous: Bool) async throws {
        let provider = PlayerStub()
        let monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider, resumeDuration: .milliseconds(400))
        cards.listen(true)
        defer { cards.listen(false) }
        let playing = try item()
        for state in [playing, try item(["playing": false]), playing] {
            provider.onChange?(state)
            cards.update(sound: brave, song: nil, monitor: monitor)
        }
        let token = try #require(cards.card?.action)
        try await Task.sleep(for: .milliseconds(250))
        cards.update(sound: brave, song: nil, monitor: monitor)
        if !continuous { cards.update(sound: nil, song: nil, monitor: monitor) }
        #expect(cards.card?.action == token)
        try await Task.sleep(for: .milliseconds(250))
        if continuous {
            #expect(cards.card?.action == token)
            cards.update(sound: nil, song: nil, monitor: monitor)
        }
        #expect(cards.card == nil && cards.app == nil)
    }

    @Test func pauseExpiresOnceAndRequiresNewSoundAfterResume() async throws {
        let provider = PlayerStub()
        let monitor = SoundMonitor(input: PermissionInput())
        let cards = NowPlayingCards(provider: provider, pauseDuration: .milliseconds(1000))
        cards.listen(true)
        defer { cards.listen(false) }
        provider.onChange?(try item())
        cards.update(sound: brave, song: nil, monitor: monitor)
        provider.onChange?(try item(["playing": false]))
        cards.update(sound: nil, song: nil, monitor: monitor)
        #expect(cards.card?.playing == false && cards.card?.action != nil)
        // An update in between must not start the second again.
        try await Task.sleep(for: .milliseconds(700))
        cards.update(sound: nil, song: nil, monitor: monitor)
        try await Task.sleep(for: .milliseconds(650))
        #expect(cards.card == nil && cards.app == nil)
        provider.onChange?(try item())
        cards.update(sound: nil, song: nil, monitor: monitor)
        #expect(cards.card == nil)
    }
}
