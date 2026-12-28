import AppKit
import HubCore
import Testing
@testable import Arrive

@MainActor
struct MusicNotchTests {
    private let model = HubModel(defaults: UserDefaults(suiteName: "MusicNotch-" + UUID().uuidString)!,
                                 songGap: .zero, clock: { 0 })
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let playing = MusicTrack(source: .appleMusic, title: "Evening Trains", artist: "North Window",
                                     isPlaying: true, canControl: true)
    private let paused = MusicTrack(source: .spotify, title: "Late Light Over the North Atlantic",
                                    artist: "Glass Harbor", isPlaying: false, canControl: true)

    @discardableResult
    private func add(_ title: String, source: String = "cli") throws -> ActivityKey {
        let job = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1,
                           title: title, state: .running,
                           eta: source == "arrive.timer" ? now.addingTimeInterval(308) : nil,
                           startedAt: now.addingTimeInterval(-292), updatedAt: now)
        try #require(try model.accept(job))
        return job.key
    }

    @Test func theWaitCardAppearsOnlyWhenThereIsSomethingToWaitFor() throws {
        defer { model.stop() }
        #expect(NotchPeek(model: model).layout.companion)
        model.setSong(playing)
        let only = NotchPeek(model: model)
        #expect(only.layout.musicOnly && only.player?.song == playing && !only.needsClock)
        #expect(only.counts.isEmpty && only.rows.isEmpty && !only.canWait)
        try add("Compile")
        let second = try add("Test")
        let waiting = NotchPeek(model: model)
        #expect(waiting.canWait && waiting.layout.companion && waiting.player?.song == playing)
        model.toggleJob(second)
        let wide = NotchPeek(model: model)
        #expect(!wide.canWait && !wide.layout.companion && wide.layout.jobs == 2)
        #expect(wide.player?.song == playing && wide.running == 2)
        model.toggleJob(second)
        model.waitForSelection()
        let grouped = NotchPeek(model: model)
        #expect(grouped.group != nil && grouped.layout.companion && grouped.player?.song == playing)
    }

    @Test func controlsStayInPlaceWhenRowsOrPlayersChange() throws {
        defer { model.stop() }
        try add("Focus", source: "arrive.timer")
        model.setSong(playing)
        let one = NotchPeek(model: model)
        #expect(one.layout.jobs == 1 && one.needsClock)
        try add("Compile")
        try add("Test")
        model.setSong(paused)
        let changed = NotchPeek(model: model, keeping: one.layout)
        #expect(changed.layout == one.layout && changed.height == one.height)
        #expect(changed.player?.song == paused && changed.more == 2 && !changed.canWait)
        model.setSong(nil)
        let ended = NotchPeek(model: model, keeping: one.layout)
        #expect(ended.layout == one.layout && ended.player == nil && !ended.canWait)
        #expect(NotchPeek(model: model).canWait)
    }

    #if DEBUG
    @Test func presenterUpdatesSongInPlaceThenReconsidersCardsAfterClose() async throws {
        _ = NSApplication.shared
        defer { model.stop() }
        guard let screen = NSScreen.screens.first(where: { NotchPlacement(screen: $0) != nil }) else { return }
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { true }, speed: 3, trackMouse: false)
        defer { presenter.refresh(summary: Summary(model), visible: false, screens: []) }
        func refresh() { presenter.refresh(summary: Summary(model), visible: true, screens: [screen]) }
        model.setSong(playing)
        refresh()
        let panel = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(panel.contentView as? NotchHostingView)
        let content = host.rootView.content
        presenter.setPreviewOpen(true)
        for _ in 0..<100 where !content.settled { try await Task.sleep(for: .milliseconds(10)) }
        try #require(content.settled && content.peek?.layout.musicOnly == true)
        try add("Compile")
        try add("Test")
        model.setSong(paused)
        refresh()
        #expect(content.peek?.player?.song == paused && content.peek?.layout.musicOnly == true)
        #expect(content.settled && presenter.currentEvent == nil)
        model.setSong(nil)
        refresh()
        #expect(content.peek?.layout.musicOnly == true && content.snapshot?.player == nil)
        model.setSong(playing)
        refresh()
        presenter.resetPeek()
        presenter.setPreviewOpen(true)
        #expect(content.peek?.canWait == true && content.peek?.player?.song == playing)
        #expect(!panel.isKeyWindow)
    }
    #endif

    @Test func renderMusicStates() async throws {
        _ = NSApplication.shared
        defer { model.stop() }
        let renderer = PeekCardRenderTests()
        func render(_ state: String, _ peek: NotchPeek) throws {
            for dark in [false, true] {
                let name = "music-\(state)-\(dark ? "dark" : "light")"
                try renderer.render(peek, summary: Summary(model), dark: dark, name: name,
                                    date: now, outputKey: "ARRIVE_MUSIC_SHOTS")
            }
        }
        await MusicPlayerIcon.prepare(playing.source)
        await MusicPlayerIcon.prepare(paused.source)
        await MusicPlayerIcon.prepare(.browser(.youtube))
        let youtube = MusicTrack(source: .browser(.youtube), title: "Roadside Rain", artist: "Moon River",
                                 isPlaying: true, canControl: true)
        let webMusic = MusicTrack(source: .browser(.youtubeMusic), title: "Night Crossing", artist: "ta.lo.mi",
                                  isPlaying: false, canControl: true)
        let web = SoundApp(key: "web", name: "Web audio", path: "", pid: 42)
        model.setSound(web)
        try render("web-audio", NotchPeek(model: model))
        model.setSound(nil)
        model.setSong(youtube)
        try render("youtube", NotchPeek(model: model))
        model.setSong(webMusic)
        try render("youtube-music-paused", NotchPeek(model: model))
        model.setSong(MusicTrack(source: .browser(.youtubeMusic), title: "", artist: "",
                                 isPlaying: true, canControl: false))
        try render("youtube-music-unknown", NotchPeek(model: model))
        model.setSong(playing)
        try render("only", NotchPeek(model: model))
        try add("Focus session", source: "arrive.timer")
        let split = NotchPeek(model: model)
        try render("timer", split)
        model.setSound(web)
        try render("web-audio-split", NotchPeek(model: model))
        model.setSound(nil)
        model.setSong(webMusic)
        try render("youtube-music-split", NotchPeek(model: model))
        model.setSong(youtube.controls(false))
        try render("youtube-read-only", NotchPeek(model: model))
        model.setSong(paused)
        try render("paused", NotchPeek(model: model))
        model.setSong(playing.controls(false))
        try render("read-only", NotchPeek(model: model))
        model.setSong(nil)
        try render("unavailable", NotchPeek(model: model, keeping: split.layout))
        model.setSong(playing)
        try add("Compile")
        try add("Test")
        try render("wait", NotchPeek(model: model))
    }
}
