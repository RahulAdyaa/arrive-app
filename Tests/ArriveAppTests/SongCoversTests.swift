import AppKit
import Testing
@testable import Arrive

/// Answers each request with whatever "macOS" reports at that moment.
@MainActor private final class CoverDesk {
    var covers: SongCovers!
    var picture: NowPlayingPicture?
    var held: [(NowPlayingPicture) -> Void] = []
    var holding = false
    var requests = 0
    var changes = 0
    /// Only `pass` moves it, so a busy Mac can't wake anything late.
    private var time = ContinuousClock.now
    private var sleepers: [(id: UUID, until: ContinuousClock.Instant, wake: CheckedContinuation<Void, any Error>)] = []

    init() {
        covers = SongCovers(now: { [unowned self] in time }, sleep: { [unowned self] in try await sleep(until: $0) }) { [unowned self] reply in
            requests += 1
            if holding { held.append(reply) }
            else if let picture { reply(picture) }
        }
        covers.onChange = { [unowned self] in changes += 1 }
    }

    private func sleep(until end: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        guard end > time else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { sleepers.append((id, end, $0)) }
        } onCancel: {
            Task { @MainActor in self.wake(id, CancellationError()) }
        }
    }

    private func wake(_ id: UUID, _ error: (any Error)? = nil) {
        guard let n = sleepers.firstIndex(where: { $0.id == id }) else { return }
        let wake = sleepers.remove(at: n).wake
        if let error { wake.resume(throwing: error) } else { wake.resume() }
    }

    /// Everything here runs on the main actor, so each task gets its turn.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// Lets this much time pass, one wake-up after the other.
    func pass(_ seconds: Double) async throws {
        let end = time + .seconds(seconds)
        await settle()
        while let next = sleepers.min(by: { $0.until < $1.until }), next.until <= end {
            time = next.until
            wake(next.id)
            await settle()
        }
        time = end
    }
}

@MainActor struct SongCoversTests {
    private let red = SongCover(data: MadeUpCover.plain(0xE03030))!
    private let blue = SongCover(data: MadeUpCover.plain(0x3080F0))!
    private let chrome = "com.google.Chrome", spotify = "com.spotify.client"

    private func item(_ title: String?, app: String, artist: String = "North Window", album: String? = nil,
                      playing: Bool = true) throws -> NowPlayingItem {
        var data: [String: Any] = ["bundleIdentifier": app, "processIdentifier": 42, "playing": playing,
                                   "artist": artist, "contentItemIdentifier": "1", "album": album ?? ""]
        data["title"] = title
        return try #require(try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: data)))
    }

    private func track(_ title: String, _ source: MusicSource = .spotify, artist: String = "North Window") throws -> CoverSong {
        try #require(CoverSong(MusicTrack(source: source, title: title, artist: artist, isPlaying: true, canControl: true)))
    }

    @Test func coverFollowsTheSongAndIsAskedForOnce() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: spotify), song = try track("One")
        desk.picture = (one, red)
        desk.covers.update(song: song, reported: one)
        try await desk.pass(0.5)
        #expect(desk.requests == 0 && desk.covers.cover == nil)
        try await desk.pass(0.6)
        #expect(desk.covers.cover == red && desk.changes == 1)
        // A pause is the same song.
        desk.covers.update(song: song, reported: try item("One", app: spotify, playing: false))
        try await desk.pass(5)
        #expect(desk.covers.cover == red && desk.requests == 1 && desk.changes == 1)

        // The old cover stays until the new one is there, then both change once.
        let two = try item("Two", app: spotify)
        desk.picture = (two, blue)
        desk.covers.update(song: try track("Two"), reported: two)
        #expect(desk.covers.cover == red)
        try await desk.pass(1.2)
        #expect(desk.covers.cover == blue && desk.changes == 2)
        // Going back needs no request.
        desk.covers.update(song: song, reported: one)
        #expect(desk.covers.cover == red)
        try await desk.pass(5)
        #expect(desk.requests == 2 && desk.covers.cover == red)
    }

    @Test func threeTriesThenTheAppIcon() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: spotify)
        desk.picture = (one, red)
        desk.covers.update(song: try track("One"), reported: one)
        try await desk.pass(1)
        #expect(desk.covers.cover == red)
        desk.picture = nil
        let two = try item("Two", app: spotify)
        desk.covers.update(song: try track("Two"), reported: two)
        try await desk.pass(0.6)
        #expect(desk.covers.cover == red)
        try await desk.pass(0.7)
        #expect(desk.covers.cover == nil)
        // A late cover still counts while it is the same song.
        desk.picture = (two, blue)
        try await desk.pass(0.6)
        #expect(desk.covers.cover == blue && desk.requests == 3)
        desk.picture = nil
        let three = try item("Three", app: spotify)
        desk.covers.update(song: try track("Three"), reported: three)
        try await desk.pass(12)
        #expect(desk.covers.cover == nil && desk.requests == 6)
    }

    @Test func previousSongsCoverIsNeverShownUnderANewTitle() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: chrome)
        desk.picture = (one, red)
        desk.covers.update(song: CoverSong(one), reported: one)
        try await desk.pass(1)
        #expect(desk.covers.cover == red)
        // Chrome and Brave report the new title with the old picture first.
        let two = try item("Two", app: chrome)
        desk.picture = (two, red)
        desk.covers.update(song: CoverSong(two), reported: two)
        try await desk.pass(1.2)
        #expect(desk.covers.cover == nil && desk.requests == 2)
        desk.picture = (two, blue)
        try await desk.pass(0.6)
        #expect(desk.covers.cover == blue)
        // Two songs from one album really do share a picture.
        let three = try item("Three", app: chrome, album: "Lines"), four = try item("Four", app: chrome, album: "Lines")
        desk.picture = (three, red)
        desk.covers.update(song: CoverSong(three), reported: three)
        try await desk.pass(1)
        desk.picture = (four, red)
        desk.covers.update(song: CoverSong(four), reported: four)
        try await desk.pass(5)
        #expect(desk.covers.cover == red && desk.requests == 5)
    }

    @Test func anOldPictureIsStillCaughtAfterGoingBack() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: spotify), two = try item("Two", app: spotify), three = try item("Three", app: spotify)
        for (song, cover) in [(one, red), (two, blue)] {
            desk.picture = (song, cover)
            desk.covers.update(song: CoverSong(song), reported: song)
            try await desk.pass(1.2)
        }
        desk.covers.update(song: CoverSong(one), reported: one)
        #expect(desk.covers.cover == red && desk.requests == 2)
        // The next song still comes with the picture of the song gone back to.
        desk.picture = (three, red)
        desk.covers.update(song: CoverSong(three), reported: three)
        try await desk.pass(1.3)
        #expect(desk.requests == 3 && desk.covers.cover == nil)
    }

    @Test func skippingSongsDoesNotKeepTheOldCoverLonger() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: spotify)
        desk.picture = (one, red)
        desk.covers.update(song: CoverSong(one), reported: one)
        try await desk.pass(1.2)
        #expect(desk.covers.cover == red)
        desk.picture = nil
        for title in ["Two", "Three", "Four"] {
            let next = try item(title, app: spotify)
            desk.covers.update(song: CoverSong(next), reported: next)
            try await desk.pass(0.5)
        }
        #expect(desk.covers.cover == nil)
    }

    @Test func aReplyForAnotherSongOrPlayerIsIgnored() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: spotify), two = try item("Two", app: spotify)
        desk.holding = true
        desk.covers.update(song: try track("One"), reported: one)
        try await desk.pass(1)
        desk.covers.update(song: try track("Two"), reported: two)
        let late = try #require(desk.held.first)
        late((one, red))
        #expect(desk.covers.cover == nil)

        // Spotify is on the notch while macOS reports Chrome.
        let video = try item("Two", app: chrome)
        desk.held = []; desk.holding = false; desk.requests = 0
        desk.picture = (video, blue)
        desk.covers.update(song: try track("Two"), reported: video)
        try await desk.pass(5)
        #expect(desk.requests == 0 && desk.covers.cover == nil)
        // It changes back, but Chrome answers in between.
        desk.covers.update(song: try track("Two"), reported: two)
        try await desk.pass(1)
        #expect(desk.requests == 1 && desk.covers.cover == nil)
        desk.picture = (two, red)
        try await desk.pass(0.8)
        #expect(desk.covers.cover == red)
        // A cover that was right stays right when another player takes over.
        desk.covers.update(song: try track("Two"), reported: video)
        try await desk.pass(2)
        #expect(desk.covers.cover == red)
    }

    @Test func browserLogoIsNotACover() async throws {
        let logo = try #require(SongCover(data: MadeUpCover.plain(0xE03030, width: 256, height: 256)))
        for (app, expected) in [(chrome, false), ("com.brave.Browser", false), ("com.apple.WebKit.GPU", true), (spotify, true)] {
            let desk = CoverDesk()
            let one = try item("One", app: app)
            desk.picture = (one, logo)
            desk.covers.update(song: CoverSong(one), reported: one)
            try await desk.pass(5)
            #expect((desk.covers.cover != nil) == expected, "\(app)")
            #expect(desk.requests == (expected ? 1 : 3))
        }
    }

    @Test func songsMatchByAppTitleAndArtist() throws {
        let one = try item("One", app: spotify, artist: "A, B")
        #expect(try track("One", artist: "A").matches(one))
        #expect(try track("One", artist: "").matches(one))
        #expect(try track("One", artist: "A, B").matches(one))
        #expect(try !track("One", artist: "C").matches(one))
        #expect(try !track("One more", artist: "A").matches(one))
        #expect(try !track("One", .appleMusic, artist: "A").matches(one))
        #expect(try track("One", .browser(.youtube), artist: "A, B").matches(item("One", app: chrome, artist: "A, B")))
        #expect(CoverSong(MusicTrack(source: .spotify, title: "", artist: "", isPlaying: true, canControl: true)) == nil)
        let video = CoverSong(one)
        #expect(video.matches(try item("One", app: spotify, artist: "A, B", playing: false)))
        #expect(video == CoverSong(try item("One", app: spotify, artist: "A, B", playing: false)))
        #expect(!video.matches(try item("One", app: spotify, artist: "A")))
    }

    @Test func anotherAppOrNoPlayerDropsTheCoverAtOnce() async throws {
        let desk = CoverDesk()
        let one = try item("One", app: spotify), video = try item("Clip", app: chrome)
        weak var image: CGImage?
        try await {
            let cover = try #require(SongCover(data: MadeUpCover.sunset))
            image = cover.image
            desk.picture = (one, cover)
            desk.covers.update(song: try track("One"), reported: one)
            try await desk.pass(1)
            #expect(desk.covers.cover == cover)
            desk.picture = nil
        }()
        #expect(image != nil)
        desk.covers.update(song: CoverSong(video), reported: video)
        #expect(desk.covers.cover == nil)
        desk.covers.update(song: nil, reported: video)
        #expect(desk.covers.cover == nil)
        // Not even the previous one is kept.
        try await desk.pass(5)
        #expect(image == nil && desk.requests == 1)
    }
}
