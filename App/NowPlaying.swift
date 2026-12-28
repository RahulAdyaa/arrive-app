import AppKit
import ArriveIPC

/// Only cleaned, displayable fields reach the hover snapshot. Tokens belong to
/// a single observed item and playback state, even across identical labels.
struct NowPlayingCard: Equatable {
    let title: String?
    let artist: String?
    let playing: Bool
    let action: UUID?
    /// macOS picked another player. It would get every button press.
    var elsewhere = false
}

/// Back and forward through macOS, for the song on the notch only.
struct SongSkips: Equatable {
    let token: UUID
    let back: Bool
    let forward: Bool
}

struct NowPlayingItem: Equatable, Sendable {
    let bundleID: String
    let parentID: String?
    let pid: pid_t
    let title: String?
    let artist: String?
    let playing: Bool
    private(set) var command: Int?
    private(set) var skips: Set<Int>
    // Never part of the item's identity, or of what a button may do.
    var time: SongTime?
    // The adapter uses the three raw metadata fields for item identity.
    // Chromium can change its content ID during a pause of the same item.
    fileprivate let identity: [String?]

    var album: String? { identity[2].flatMap { $0.isEmpty ? nil : $0 } }

    func sameItem(as other: Self) -> Bool {
        bundleID == other.bundleID && parentID == other.parentID &&
            pid == other.pid && identity == other.identity
    }

    /// The number macOS uses, if the player offers this command now.
    func number(for command: MusicCommand) -> Int? {
        switch command {
        case .playPause: self.command
        case .next: skips.contains(4) ? 4 : nil
        case .previous: skips.contains(5) ? 5 : nil
        }
    }

    func permits(_ other: Self, _ command: MusicCommand = .playPause) -> Bool {
        let number = number(for: command)
        return number != nil && number == other.number(for: command) && sameItem(as: other) &&
            (command != .playPause || playing == other.playing)
    }

    /// Without anything a button could do.
    fileprivate var silent: Self {
        var copy = self
        copy.command = nil
        copy.skips = []
        return copy
    }

    fileprivate var timeless: Self {
        var copy = self
        copy.time = nil
        return copy
    }
}

/// The stream's first message and item changes are full snapshots. Subsequent
/// diffs may explicitly clear keys. Unknown metadata never enters the cache.
struct NowPlayingDecoder {
    private static let fields: Set<String> = [
        "processIdentifier", "bundleIdentifier", "parentApplicationBundleIdentifier",
        "title", "artist", "album", "uniqueIdentifier", "contentItemIdentifier",
        "playing", "supportedCommands", "isAdvertisement",
        "durationMicros", "elapsedTimeMicros", "timestampEpochMicros", "playbackRate"
    ]
    private var state: [String: Any]?
    private var time: SongTime?
    private enum Invalid: Error { case frame }

    private static func bool(_ raw: Any?) -> Bool? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func int(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString: n.objCType)) else { return nil }
        return Int(exactly: n)
    }

    private static func unpack(_ data: Data, limit: Int = 65_536) throws -> Any {
        guard data.count <= limit else { throw Invalid.frame }
        return try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    }

    mutating func stream(_ line: Data) throws -> NowPlayingItem? {
        guard let frame = try Self.unpack(line) as? [String: Any], frame["type"] as? String == "data",
              let partial = Self.bool(frame["diff"]), !partial || state != nil,
              let payload = frame["payload"] as? [String: Any] else { throw Invalid.frame }
        var next = partial ? state ?? [:] : [:]
        for (key, value) in payload where Self.fields.contains(key) {
            next[key] = value is NSNull ? nil : value
        }
        state = next
        let item = Self.item(next, after: time)
        time = item?.time
        return item
    }

    static func snapshot(_ data: Data) throws -> NowPlayingItem? {
        let value = try unpack(data)
        if value is NSNull { return nil }
        guard let payload = value as? [String: Any] else { throw Invalid.frame }
        return item(payload.filter { !($0.value is NSNull) })
    }

    /// Every process of one app. Broken entries are left out.
    static func songs(_ data: Data) throws -> [NowPlayingItem] {
        guard let list = try unpack(data) as? [[String: Any]] else { throw Invalid.frame }
        return list.compactMap { item($0.filter { !($0.value is NSNull) }) }
    }

    /// One reply that may include the picture. Decode it away from the main thread.
    /// With a process, the reply is a list of one app's processes.
    static let pictureLimit = 4_194_304
    static func picture(_ data: Data, of pid: pid_t? = nil) -> NowPlayingPicture? {
        guard let value = try? unpack(data, limit: pictureLimit) else { return nil }
        let found = pid == nil ? [value as? [String: Any]].compactMap { $0 }
            : (value as? [[String: Any]] ?? []).filter { int($0["processIdentifier"]) == pid.map(Int.init) }
        guard found.count == 1, let payload = found.first, let item = item(payload.filter { !($0.value is NSNull) }),
              let text = payload["artworkData"] as? String, let raw = Data(base64Encoded: text),
              let cover = SongCover(data: raw) else { return nil }
        return (item, cover)
    }

    private static func item(_ raw: [String: Any], after last: SongTime? = nil) -> NowPlayingItem? {
        guard let number = int(raw["processIdentifier"]), let pid = pid_t(exactly: number), pid > 0,
              let bundle = raw["bundleIdentifier"] as? String, !bundle.isEmpty,
              let playing = bool(raw["playing"]) else { return nil }
        let parent = raw["parentApplicationBundleIdentifier"] as? String
        if raw["parentApplicationBundleIdentifier"] != nil && parent == nil { return nil }
        let keys = ["title", "artist", "album"]
        guard keys.allSatisfy({ raw[$0] == nil || raw[$0] is String }) else { return nil }
        var identity = keys.map { raw[$0] as? String }
        let title = MediaWire.label(raw["title"] as? String)
        let artist = MediaWire.label(raw["artist"] as? String)
        var identifiable = true
        if title == nil {
            // Untitled items have no reliable name for the pre-send recheck.
            let ids = ["uniqueIdentifier", "contentItemIdentifier"].map { key -> String? in
                if let id = int(raw[key]), id > 0 { return "n\(id)" }
                if let id = raw[key] as? String, !id.isEmpty { return "s" + id }
                return nil
            }
            identity += ids
            identifiable = ids.contains { $0 != nil }
        }
        let expected = playing ? 1 : 0
        let commands = (raw["supportedCommands"] as? [[String: Any]]) ?? []
        let controllable = identifiable && (raw["isAdvertisement"] == nil || bool(raw["isAdvertisement"]) == false)
        func offers(_ command: Int) -> Bool {
            let matching = commands.filter { int($0["id"]) == command }
            return controllable && matching.count == 1 && bool(matching[0]["enabled"]) == true
        }
        return NowPlayingItem(bundleID: bundle, parentID: parent, pid: pid, title: title, artist: artist,
                              playing: playing, command: offers(expected) ? expected : nil,
                              skips: Set([4, 5].filter(offers)),
                              time: SongTime(raw, playing: playing, after: last), identity: identity)
    }
}

/// Enrich only a winner of the existing audibility gate. A paused item can
/// retain its button without keeping a tap, the wave or the gate alive.
@MainActor final class NowPlayingCards {
    private let provider: NowPlayingProviding
    private let pauseDuration: Duration
    private let resumeDuration: Duration
    private let lookup: (String) -> (name: String, path: String)?
    private(set) var listening = false
    /// The player that macOS picked, and that gets every command.
    private var current: NowPlayingItem?
    private var clock: SongClock
    /// What the clock read last.
    private var read: NowPlayingItem?
    private var presented: NowPlayingItem?
    private var skipping: NowPlayingItem?
    private var expiry: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    private var hasSound = false
    /// Everything this adds to the view.
    struct Playback: Equatable {
        fileprivate(set) var app: SoundApp?
        fileprivate(set) var card: NowPlayingCard?
        fileprivate(set) var time: SongTime?
        fileprivate(set) var skips: SongSkips?
    }
    private(set) var playback = Playback()
    var app: SoundApp? { playback.app }
    var card: NowPlayingCard? { playback.card }
    private(set) lazy var covers = SongCovers { [weak self] in self?.askCover($0) }
    var onChange: (() -> Void)?

    /// macOS can pick a paused player while another one plays on. Then this
    /// asks for the song of the app that is heard.
    private struct Asking {
        let app: SoundApp
        let bundleID: String
        let monitor: SoundMonitor
        var task: Task<Void, Never>
        var answered = false
        var seldom = false
    }
    private var asking: Asking?
    /// The song of the app that is heard. Only while macOS picked another player.
    private var aside: NowPlayingItem?
    private let askEvery: Duration
    private let askAgain: Duration
    private let askSeldom: Duration

    init(provider: NowPlayingProviding, pauseDuration: Duration = .seconds(300),
         resumeDuration: Duration = .seconds(4), titleWait: Duration = .seconds(2),
         askEvery: Duration = .seconds(3), askAgain: Duration = .milliseconds(500),
         askSeldom: Duration = .seconds(10),
         lookup: @escaping (String) -> (String, String)? = { id in
             guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: { !$0.isTerminated && $0.isFinishedLaunching }),
                   let name = MediaWire.label(app.localizedName) else { return nil }
             return (name, app.bundleURL?.path ?? "")
         }) {
        self.provider = provider
        clock = SongClock(wait: titleWait)
        self.askEvery = askEvery
        self.askAgain = askAgain
        self.askSeldom = askSeldom
        self.pauseDuration = pauseDuration
        self.resumeDuration = resumeDuration
        self.lookup = lookup
    }

    func listen(_ enabled: Bool) {
        guard listening != enabled else { return }
        listening = enabled
        if enabled {
            provider.onChange = { [weak self] item in
                guard let self, self.listening, self.current != item else { return }
                let sameSong = item.map { self.current?.sameItem(as: $0) == true } ?? false
                self.current = item
                if !sameSong { self.askSooner() }
                self.onChange?()
            }
            provider.start()
        } else {
            provider.onChange = nil
            provider.stop()
            stopAsking()
            current = nil
            read = nil
            clock = SongClock(wait: clock.wait)
            settle(at: nil)
            clear()
            follow(nil, reported: nil)
        }
    }

    /// A new title came with the last position. If the player says nothing
    /// else by `due`, the time runs on.
    private func settle(at due: ContinuousClock.Instant?) {
        settling?.cancel()
        settling = due.map { due in
            Task { [weak self] in
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.settling = nil
                self.clock.settle()
                self.onChange?()
            }
        }
    }

    private func hold(for duration: Duration) {
        expiry?.cancel()
        let end = ContinuousClock.now + duration
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.expiry = nil
            // Uninterrupted audio keeps its card and action token when the
            // resume window ends. A later loss of sound clears normally.
            if self.hasSound, self.presented?.playing == true { return }
            self.clear()
            self.onChange?()
        }
    }

    private func clear() {
        expiry?.cancel()
        expiry = nil
        hasSound = false
        presented = nil
        playback.app = nil
        playback.card = nil
    }

    /// The cover, the time and back/forward all belong to one song. macOS
    /// reports one player at a time, which may not be the one on the notch.
    private func follow(_ song: CoverSong?, reported: NowPlayingItem?, native: Bool = false) {
        // The very same song may be back with the first answer.
        covers.update(song: song, reported: reported, resting: asking?.answered == false)
        let item = reported.flatMap { song?.matches($0) == true ? $0.timeless : nil }
        playback.time = item == nil ? nil : clock.time
        // Spotify and Apple Music have their own commands.
        guard let item, !native, !item.skips.isEmpty else {
            skipping = nil
            playback.skips = nil
            return
        }
        defer { skipping = item }
        if let skipping, skipping.sameItem(as: item), skipping.skips == item.skips { return }
        playback.skips = SongSkips(token: UUID(), back: item.permits(item, .previous), forward: item.permits(item, .next))
    }

    private func owner(_ sound: SoundApp, item: NowPlayingItem, monitor: SoundMonitor) -> SoundApp? {
        let key = item.parentID ?? item.bundleID
        guard !MusicSource.native.contains(where: { $0.bundleID == key || $0.bundleID == item.bundleID }),
              monitor.matchesOutput(sound, pid: item.pid) else { return nil }
        if sound.key == "web" {
            // WebKit audio is attributed to the helper. Resolve its owner
            // only for the exact process identified by the current player.
            guard !key.hasPrefix("com.apple.WebKit."), let host = lookup(key) else { return nil }
            return SoundApp(key: sound.key, name: host.name, path: host.path, pid: sound.pid)
        }
        guard sound.key == item.bundleID || sound.key == item.parentID else { return nil }
        return sound
    }

    private static func bundleID(_ sound: SoundApp) -> String? {
        // The helper of every WebKit app. Only its process says whose it is.
        let id = sound.key == "web" ? "com.apple.WebKit.GPU" : sound.key
        guard id.count <= 155, id.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              !MusicSource.native.contains(where: { $0.bundleID == id }) else { return nil }
        return id
    }

    /// The heard process itself, playing something with a title.
    private func fits(_ item: NowPlayingItem, _ sound: SoundApp, _ monitor: SoundMonitor) -> Bool {
        item.playing && item.title != nil && owner(sound, item: item, monitor: monitor) != nil
    }

    /// Whether macOS picked the app that is heard. A held card stays with
    /// its player after the audio client has closed.
    private func picked(_ sound: SoundApp, _ monitor: SoundMonitor) -> Bool {
        guard let current else { return false }
        return monitor.matchesOutput(sound, pid: current.pid) ||
            (presented?.sameItem(as: current) == true && monitor.matchesOutput(sound, pid: current.pid, paused: true))
    }

    /// What macOS picked, or the song that is heard instead, if known.
    private func reported(_ sound: SoundApp?, _ song: MusicTrack?, _ monitor: SoundMonitor) -> NowPlayingItem? {
        guard listening, song == nil, let sound, let id = Self.bundleID(sound), !picked(sound, monitor) else {
            stopAsking()
            return current
        }
        if asking?.app != sound {
            stopAsking()
            asking = Asking(app: sound, bundleID: id, monitor: monitor, task: ask(id, sound, monitor))
        }
        if let aside, !fits(aside, sound, monitor) { self.aside = nil }
        return aside
    }

    /// At once, then again and again until `stopAsking`. That also drops an
    /// answer on its way. After five without a song it asks less often.
    private func ask(_ id: String, _ sound: SoundApp, _ monitor: SoundMonitor) -> Task<Void, Never> {
        Task { [weak self, provider, askEvery, askAgain, askSeldom] in
            var missed = false, empty = 0
            while !Task.isCancelled {
                let answer = await provider.songs(of: id) ?? []
                guard let self, !Task.isCancelled else { return }
                let found = answer.filter { self.fits($0, sound, monitor) }
                let next = found.count == 1 ? found[0] : nil
                // Between two songs a page may have none for a moment.
                let hold = next == nil && self.aside != nil && !missed
                missed = next == nil
                empty = missed ? empty + 1 : 0
                self.asking?.answered = true
                self.asking?.seldom = empty >= 5
                if !hold, next != self.aside {
                    self.aside = next
                    self.onChange?()
                }
                do { try await Task.sleep(for: hold ? askAgain : empty >= 5 ? askSeldom : askEvery) } catch { return }
            }
        }
    }

    /// Another song was picked, so the heard one may have changed as well.
    private func askSooner() {
        guard let asking, asking.seldom else { return }
        asking.task.cancel()
        self.asking?.seldom = false
        self.asking?.task = ask(asking.bundleID, asking.app, asking.monitor)
    }

    private func stopAsking() {
        asking?.task.cancel()
        asking = nil
        aside = nil
    }

    private func askCover(_ reply: @escaping (NowPlayingPicture) -> Void) {
        if let asking, let aside { provider.cover(of: asking.bundleID, pid: aside.pid, reply) }
        else { provider.cover(reply) }
    }

    func update(sound: SoundApp?, song: MusicTrack?, monitor: SoundMonitor) {
        let reported = reported(sound, song, monitor)
        if read != reported {
            read = reported
            clock.read(reported)
            settle(at: clock.due)
        }
        let elsewhere = aside != nil
        // Without a title, nothing says which song a cover belongs to.
        defer {
            let shown = listening ? song.flatMap(CoverSong.init) ?? (card?.title == nil ? nil : presented.map(CoverSong.init)) : nil
            follow(shown, reported: elsewhere ? reported?.silent : reported, native: song?.source.isBrowser == false)
        }
        guard listening, let item = (elsewhere ? reported?.silent : reported)?.timeless, song == nil else { clear(); return }
        let sameItem = presented?.sameItem(as: item) == true
        // The old sound may still count after its audio client has closed.
        // Keep validating the held owner until sound drops and qualifies again.
        let heldTail = hasSound && sameItem && expiry != nil
        if item.playing, let sound, !heldTail {
            guard let owner = owner(sound, item: item, monitor: monitor) else {
                clear()
                return
            }
            expiry?.cancel()
            expiry = nil
            playback.app = owner
        } else {
            // Only a held pause can bridge the sound gate on resume. Normal
            // loss of sound during playback must still clear immediately.
            guard let app, sameItem,
                  !item.playing || expiry != nil,
                  monitor.matchesOutput(app, pid: item.pid, paused: true),
                  sound == nil || (sound?.key == app.key && sound?.pid == app.pid) else {
                clear()
                return
            }
        }
        hasSound = sound != nil
        // Measure from the playback transition, even if the old sound has
        // not expired yet. Metadata and routing updates cannot extend it.
        if sameItem, presented?.playing != item.playing {
            hold(for: item.playing ? resumeDuration : pauseDuration)
        }
        guard presented != item || card?.elsewhere != elsewhere else { return }
        presented = item
        playback.card = NowPlayingCard(title: item.title, artist: item.artist, playing: item.playing,
                                       action: item.command == nil ? nil : UUID(), elsewhere: elsewhere)
    }

    func perform(_ command: MusicCommand, _ token: UUID) {
        let play = command == .playPause
        guard listening, (play ? card?.action : playback.skips?.token) == token,
              let item = play ? presented : skipping,
              let current, item.permits(current, command) else { return }
        provider.perform(command, on: item)
    }
}
