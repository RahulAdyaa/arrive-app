import ArriveIPC
import Foundation

/// The song on the notch, in the terms that macOS media controls use.
struct CoverSong: Equatable {
    let app: String
    private let title: String?
    private let artist: String?
    // Set when the card itself comes from media controls.
    private let item: NowPlayingItem?

    init(_ item: NowPlayingItem) {
        app = item.parentID ?? item.bundleID
        title = item.title
        artist = item.artist
        self.item = item
    }

    init?(_ track: MusicTrack) {
        guard let title = MediaWire.label(track.title) else { return nil }
        app = track.source.bundleID
        self.title = title
        artist = MediaWire.label(track.artist)
        item = nil
    }

    static func == (first: Self, other: Self) -> Bool {
        if let item = first.item, let next = other.item { return item.sameItem(as: next) }
        return first.item == nil && other.item == nil && first.app == other.app &&
            first.title == other.title && first.artist == other.artist
    }

    func matches(_ reported: NowPlayingItem) -> Bool {
        if let item { return item.sameItem(as: reported) }
        guard app == reported.bundleID || app == reported.parentID, title == reported.title else { return false }
        // Players may name one artist here and all of them there.
        guard let artist, let other = reported.artist else { return true }
        return artist.contains(other) || other.contains(artist)
    }
}

/// Decides which cover belongs to the song on the notch. macOS reports one
/// player at a time, so a cover counts only when it reports this very song.
/// Only the current and the previous cover are kept, in memory.
@MainActor final class SongCovers {
    typealias Sleep = @MainActor (ContinuousClock.Instant) async throws -> Void
    typealias Ask = (@escaping (NowPlayingPicture) -> Void) -> Void
    // Browsers need about 0.6 s to replace the previous cover.
    private static let tries = [0.8, 1.5, 4]
    private static let grace = 1.0

    private(set) var cover: SongCover?
    var onChange: (() -> Void)?
    private let ask: Ask
    private let now: () -> ContinuousClock.Instant
    private let sleep: Sleep
    private var song: CoverSong?
    private var found = false
    private var reported: NowPlayingItem?
    private var since: ContinuousClock.Instant
    // The last accepted cover, and the one before it.
    private var latest: (song: CoverSong, picture: NowPlayingPicture)?
    private var previous: (song: CoverSong, picture: NowPlayingPicture)?
    /// The cover of a song that may be back in a moment. Not shown.
    private var rested: (song: CoverSong, picture: NowPlayingPicture)?
    private var asking: Task<Void, Never>?
    private var keeping: Task<Void, Never>?

    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         sleep: @escaping Sleep = { try await Task.sleep(until: $0, clock: .continuous) }, ask: @escaping Ask) {
        self.now = now
        self.sleep = sleep
        since = now()
        self.ask = ask
    }

    func update(song next: CoverSong?, reported item: NowPlayingItem?, resting: Bool = false) {
        if item.map({ reported?.sameItem(as: $0) == true }) != true { since = now() }
        reported = item
        guard let next else {
            let rest = !resting ? nil : found ? latest : rested
            clear()
            rested = rest
            return
        }
        if next != song { change(to: next) }
        guard let item, next.matches(item) else {
            asking?.cancel()
            asking = nil
            return
        }
        if !found && asking == nil { start(next) }
    }

    private func clear() {
        asking?.cancel()
        asking = nil
        keeping?.cancel()
        keeping = nil
        song = nil
        found = false
        previous = nil
        latest = nil
        rested = nil
        show(nil)
    }

    private func change(to next: CoverSong) {
        let old = song
        asking?.cancel()
        asking = nil
        // Another app's cover never stays, not even for a moment.
        guard let old, old.app == next.app else {
            let back = rested.flatMap { $0.song == next ? $0 : nil }
            clear()
            song = next
            guard let back else { return }
            found = true
            latest = back
            show(back.picture.cover)
            return
        }
        let back = previous.flatMap { $0.song == next ? $0 : nil }
        if found { previous = latest }
        song = next
        found = back != nil
        if let back {
            keeping?.cancel()
            keeping = nil
            // The next song may still come with this picture.
            latest = back
            show(back.picture.cover)
            return
        }
        // Skipping on doesn't give the old cover another second.
        guard cover != nil, keeping == nil else { return }
        let end = now() + .seconds(Self.grace)
        keeping = Task { [weak self, sleep] in
            do { try await sleep(end) } catch { return }
            guard let self, !Task.isCancelled, !self.found else { return }
            self.keeping = nil
            self.show(nil)
        }
    }

    private func start(_ song: CoverSong) {
        // Count from the moment macOS reported the song. One that has been
        // there for a while can be asked for straight away.
        let start = max(since, now() - .seconds(Self.tries[0]))
        asking = Task { [weak self, sleep] in
            for wait in Self.tries {
                do { try await sleep(start + .seconds(wait)) } catch { return }
                guard let self, !Task.isCancelled, !self.found else { return }
                self.ask { [weak self] in self?.receive($0, for: song) }
            }
        }
    }

    private func receive(_ picture: NowPlayingPicture, for asked: CoverSong) {
        guard !found, song == asked, asked.matches(picture.item),
              let reported, asked.matches(reported), !isLogo(picture) else { return }
        // A browser reports the new title with the old picture at first.
        // Trust the same picture again only within one album.
        if let latest, latest.song != asked, latest.picture.cover.fingerprint == picture.cover.fingerprint,
           picture.item.album == nil || latest.picture.item.album != picture.item.album { return }
        latest = (asked, picture)
        found = true
        asking?.cancel()
        keeping?.cancel()
        keeping = nil
        show(picture.cover)
    }

    /// With no cover on the page, Chromium sends its own 256 px logo.
    /// It scales real covers down to 150 px.
    private func isLogo(_ picture: NowPlayingPicture) -> Bool {
        let browsers = ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
                        "com.operasoftware.Opera", "company.thebrowser.", "org.chromium."]
        return picture.cover.original == CGSize(width: 256, height: 256) &&
            browsers.contains { picture.item.bundleID.hasPrefix($0) }
    }

    private func show(_ next: SongCover?) {
        guard next != cover else { return }
        cover = next
        onChange?()
    }
}
