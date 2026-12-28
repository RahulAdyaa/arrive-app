import Foundation

/// One song or sound for the music view, whichever player it comes from.
struct SongPlayer: Equatable {
    var song: MusicTrack?
    var sound: SoundApp?
    var card: NowPlayingCard?
    var cover: SongCover?
    var time: SongTime?
    var skips: SongSkips?
    /// Where the sound comes out, unless it's the Mac's own speakers.
    var output: String?
    /// Whether the wave is switched on for this player.
    var wave = false
    /// The last song, still on screen while the next one loads.
    var held = false

    private var named: String? { sound == nil ? song.flatMap { $0.title.isEmpty ? nil : $0.title } : card?.title }
    /// Has a title or a button. Anything else is only a sound.
    var isSong: Bool { named != nil || offers(.playPause) }
    var hasTitle: Bool { named != nil }
    var name: String { sound?.name ?? song?.source.applicationName ?? "" }
    var title: String { named ?? name }
    var isPlaying: Bool { sound == nil ? song?.isPlaying == true : card?.playing != false }
    var artist: String {
        guard hasTitle else {
            if let sound, card == nil { return sound.subtitle }
            return isPlaying ? "Playing" : "Paused"
        }
        let artist = sound == nil ? song?.artist : card?.artist
        return artist.flatMap { $0.isEmpty ? nil : $0 } ?? name
    }

    /// A paused song isn't coming out anywhere.
    var place: String? { isPlaying ? output : nil }

    private var isNative: Bool { sound == nil && song?.source.isBrowser == false }

    func offers(_ command: MusicCommand) -> Bool {
        if command == .playPause || isNative { return sound == nil ? song?.canControl == true : card?.action != nil }
        return command == .previous ? skips?.back == true : skips?.forward == true
    }

    /// Every button would go to another player, so there are none.
    var hasButtons: Bool { sound == nil || card?.elsewhere != true }

    func can(_ command: MusicCommand) -> Bool { !held && offers(command) }

    /// The same song and state. The cover and the time can change under a press.
    func matches(_ other: Self) -> Bool { song == other.song && sound == other.sound && card == other.card }
}

extension SongPlayer {
    @MainActor init?(_ model: HubModel) {
        let app = model.displaySound
        guard app != nil || model.song != nil else { return nil }
        self.init(song: app == nil ? model.song : nil, sound: app, card: app == nil ? nil : model.nowPlayingCard,
                  cover: model.cover, time: model.songTime, skips: model.songSkips, output: model.output?.name, wave: model.showsWave)
    }
}

extension HubModel {
    var showsWave: Bool { showsWave(song: song, sound: displaySound) }

    /// The switches for the wave: one for other apps' sound, two for music.
    func showsWave(song: MusicTrack?, sound: SoundApp?) -> Bool {
        if sound != nil { return showAnySound }
        guard showMusic, showMusicWave, let song else { return false }
        return !song.source.isBrowser || (chromeWaveEnabled && song.browser != nil)
    }

    func press(_ command: MusicCommand, on shown: SongPlayer) {
        guard shown.can(command), let player, !player.held, player.matches(shown) else { return }
        if command != .playPause, let skips = shown.skips { skipSong(command, skips.token) }
        else if let token = shown.card?.action { controlNowPlaying(token) }
        else { musicCommand(command) }
    }
}
