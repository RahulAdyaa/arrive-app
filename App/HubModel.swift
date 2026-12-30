import AppKit
import ArriveIPC
import HubCore
import IOKit.pwr_mgt
import UserNotifications

extension ActivityKey {
    var terminalSource: TerminalSource? { TerminalSource(rawValue: source) }

    var sourceLabel: String? {
        switch terminalSource {
        case .run: return nil
        case .zsh: return "zsh"
        case nil:
            switch source {
            case DownloadInfo.source: return "Chrome"
            case DownloadInfo.localSource: return "Browser"
            case "github.actions": return "GitHub"
            default: return source
            }
        }
    }
}

/// All presenters observe this object. Only the receiver clock drives liveness.
@MainActor
final class HubModel: ObservableObject {
    private(set) var store = HubStore()
    private(set) var excluded: Set<ActivityKey> = []
    // Each wait group owns its finish alert. macOS banners still require
    // the separate app-wide opt-in, which the group pill never changes.
    private(set) var groupAlertsOn = true
    private let publication = DisplayPulse()
    @Published var problem: String?
    @Published var notice: String?
    @Published private(set) var notificationsOn: Bool
    @Published private(set) var hideNotch: Bool
    @Published private(set) var keepAwake: Bool
    @Published private(set) var showDownloadFileNames: Bool
    private let defaults: UserDefaults
    private let clock: () -> TimeInterval
    private var runNumbers: [ActivityKey: Int] = [:]
    // Highest reported quarter per measured job. A lost job may reconnect
    // with a new sequence or even a lower estimate of its progress.
    private var reportedQuarter: [ActivityKey: Int] = [:]
    // Only small, live downloads awaiting their first stretch. The normal
    // heartbeat timer promotes them even if their byte count hasn't changed.
    private var quietUntil: [ActivityKey: TimeInterval] = [:]
    private struct TitleRuns {
        var visible = 0
        var latest = 0
    }
    private var runsByTitle: [String: TitleRuns] = [:]
    private var timer: Timer?
    private var sleepAssertion: IOPMAssertionID = 0
    private var lastEvent: TimeInterval = -.infinity
    private var clearNotice: Task<Void, Never>?
    private var history: DurationHistory?
    private struct TimedRun {
        let digest: String
        let usual: TimeInterval?
    }
    private var timedRuns: [ActivityKey: TimedRun] = [:]
    private var learningSince: Date = .distantPast

    // Wall-clock durations across lid sleep don't describe the work. Drop
    // live estimates too, so they can't wake up falsely reporting an overrun.
    func willSleep() {
        systemAsleep = true
        agents.sleep()
        syncSoundMonitoring()
        learningSince = .distantFuture
        timedRuns.removeAll()
    }

    func didWake(at wake: Date = .now) {
        // Includes late first snapshots and reconnects from before sleep.
        systemAsleep = false
        agents.wake()
        syncSoundMonitoring()
        learningSince = wake
        timedRuns.removeAll()
        schedulePublication()
    }
    var paths: HubPaths? {
        didSet {
            history?.flush()
            timedRuns.removeAll()
            stopwatch = nil
            if let file = stopwatchFile {
                do { stopwatch = try StopwatchState.load(from: file) }
                catch { showNotice("Couldn’t restore the stopwatch.") }
            }
            history = paths.map { DurationHistory(paths: $0) }
            history?.onSaveError = { [weak self] in
                self?.showNotice("Couldn’t save time estimates on this Mac.")
            }
            syncSoundMonitoring()
            syncBrowserDownloads()
        }
    }
    // An advertised action is usable only on the accepting live connection.
    private var revealable: [ActivityKey: Int] = [:]
    var onReveal: ((ActivityKey, Int) -> Void)?

    func updateReveal(_ key: ActivityKey, seq: Int, available: Bool) {
        guard key.source == "chrome.downloads", let job = store.records[key]?.activity,
              job.seq == seq, job.state == .succeeded, job.action?.kind == "revealInFinder" else { return }
        let next = available ? seq : nil
        guard revealable[key] != next else { return }
        revealable[key] = next
        schedulePublication()
    }

    func canReveal(_ job: Activity) -> Bool {
        if job.source == DownloadInfo.localSource { return browserDownloads.file(job.key) != nil && job.state == .succeeded }
        return onReveal != nil && revealable[job.key] == job.seq && job.state == .succeeded
            && job.action?.kind == "revealInFinder"
    }

    func reveal(_ key: ActivityKey) {
        guard let job = store.records[key]?.activity, canReveal(job) else { return }
        guard let file = browserDownloads.file(key) else { onReveal?(key, job.seq); return }
        if !openPlace(.file(file)) { showNotice("That file was moved or deleted.") }
    }

    /// The app that each job's first message came from, for as long as its row.
    private var origins: [ActivityKey: SourceApp] = [:]
    /// Replaced in tests. Nothing of the person's is opened there.
    var openPlace: (SourcePlace) -> Bool = { SourceOpen.open($0) }

    /// Comes just before the activity itself, so its row doesn't exist yet.
    func setOrigin(_ key: ActivityKey, _ app: SourceApp?) {
        if origins.count >= 256 { origins = origins.filter { store.records[$0.key] != nil } }
        guard origins[key] != app else { return }
        origins[key] = app
        if store.records[key] != nil { schedulePublication() }
    }

    /// Where a click on this row leads. Nil for clocks, which live in Arrive.
    func place(_ key: ActivityKey) -> SourcePlace? {
        guard !key.isClock, let job = store.records[key]?.activity else { return nil }
        if canReveal(job) { return browserDownloads.file(key).map(SourcePlace.file) ?? .reveal }
        if let run = job.run { return .page(run.page) }
        if job.source == DownloadInfo.localSource { return browserDownloads.source(key) }
        return origins[key].map(SourcePlace.app)
    }

    /// False if there is nothing to open any more. Arrive then shows its panel.
    @discardableResult func open(_ key: ActivityKey) -> Bool {
        guard let place = place(key) else { return false }
        if store.records[key].map({ canReveal($0.activity) }) == true { reveal(key); return true }
        return openPlace(place)
    }

    /// The player, or the app that makes the sound. Nil if macOS can't say.
    func place(_ player: SongPlayer) -> SourcePlace? {
        if let sound = player.sound {
            guard sound.key != "web", !sound.key.hasPrefix("other:") else { return nil }
            // It was found running, so it started before this moment.
            return .app(SourceApp(pid: sound.pid, name: sound.name, bundle: sound.path == sound.key ? nil : sound.key))
        }
        return player.song.map { song in
            .running(bundle: song.source.bundleID, name: song.source.isBrowser ? "Chrome" : song.source.applicationName)
        }
    }

    @discardableResult func open(_ player: SongPlayer) -> Bool { place(player).map(openPlace) ?? false }

    let shelf = FileShelf()
    @Published private(set) var showShelf: Bool

    func toggleShelf() {
        showShelf.toggle()
        defaults.set(showShelf, forKey: "showShelf")
        if !showShelf { shelf.clear() }
        onChange?()
    }

    /// The clipboard is read on this click only, never watched.
    func keepCopiedFiles(from board: NSPasteboard = .general) {
        guard showShelf else { return }
        if shelf.add(FileShelf.urls(on: board)) == 0 { showNotice("Copy a file in the Finder first.") }
    }

    @Published private(set) var showBrowserDownloads: Bool
    let browserDownloads: BrowserDownloads

    func toggleBrowserDownloads() {
        showBrowserDownloads.toggle()
        defaults.set(showBrowserDownloads, forKey: "showBrowserDownloads")
        syncBrowserDownloads()
        sayDownloadFolders()
        onChange?()
    }

    static let mostDownloadFolders = 5
    /// Chosen in the macOS folder picker, besides Downloads itself.
    @Published private(set) var downloadFolders: [URL]
    /// Opens that picker, which leads to `addDownloadFolders`.
    var onAddDownloadFolder: (() -> Void)?

    func addDownloadFolders(_ picked: [URL]) {
        var next = downloadFolders, full = false
        for folder in picked.map(BrowserDownloads.real) where folder.path != browserDownloads.folder.path && !next.contains(where: { $0.path == folder.path }) {
            if next.count < Self.mostDownloadFolders { next.append(folder) } else { full = true }
        }
        saveDownloadFolders(next)
        if full { showNotice("Arrive can watch \(Self.mostDownloadFolders) folders besides Downloads. Remove one first.") }
    }

    func removeDownloadFolder(_ folder: URL) { saveDownloadFolders(downloadFolders.filter { $0.path != folder.path }) }

    private func saveDownloadFolders(_ next: [URL]) {
        downloadFolders = next
        defaults.set(next.map(\.path), forKey: "downloadFolders")
        browserDownloads.more = next
        sayDownloadFolders()
        onChange?()
    }

    /// One line, so long lists are cut.
    var downloadFoldersLine: String {
        var names = ["Downloads"] + downloadFolders.map(\.lastPathComponent)
        if names.count > 4 { names = names.prefix(3) + ["\(names.count - 3) more"] }
        let last = names.removeLast()
        return "Shows files saved directly in " + (names.isEmpty ? last : names.joined(separator: ", ") + " and " + last) + "."
    }

    private func sayDownloadFolders() {
        if showBrowserDownloads { showNotice(downloadFoldersLine) } else { clearNotice?.cancel(); notice = nil }
    }

    /// A finished download is of use for a while, to find the file.
    static let downloadStays: TimeInterval = 300
    private var openLists: Set<AgentUsage.Surface> = []
    private var seenDownloads: Set<ActivityKey> = []
    private var tidying: Task<Void, Never>?

    /// The hovered notch and the clicked panel say when they open and close.
    func setListVisible(_ surface: AgentUsage.Surface, _ shown: Bool) {
        agents.usage.setVisible(surface, shown)
        guard openLists.contains(surface) != shown else { return }
        if shown { openLists.insert(surface) } else { openLists.remove(surface) }
        seenDownloads = Set(store.records.values.filter { Self.isOver($0.activity) }.map(\.activity.key))
        tidyDownloads()
    }

    /// A failure stays until somebody clears it.
    private static func isOver(_ job: Activity) -> Bool { job.isDownload && (job.state == .succeeded || job.state == .cancelled) }

    /// Finished downloads leave by themselves, once they have been seen and no
    /// list is open. Nothing happens to the files.
    func tidyDownloads(at now: Date = .now) {
        tidying?.cancel()
        tidying = nil
        guard openLists.isEmpty else { return }
        let ends = seenDownloads.filter { !inGroup($0) }.compactMap { key in
            store.records[key].map { (key: key, leaves: $0.activity.effectiveEnd + Self.downloadStays) }
        }
        let gone = ends.filter { $0.leaves <= now }.map(\.key)
        if !gone.isEmpty { dismiss(gone) }
        guard let next = ends.map(\.leaves).filter({ $0 > now }).min() else { return }
        tidying = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(next.timeIntervalSince(now)), tolerance: .seconds(1)) } catch { return }
            self?.tidyDownloads()
        }
    }

    // Only the copy of Arrive that holds the folder lock watches.
    private func syncBrowserDownloads() {
        if showBrowserDownloads && paths != nil { browserDownloads.start() }
        else { browserDownloads.stop() }
    }

    @Published private var declinedPlayback: Bool

    var offersPlayback: Bool {
        !declinedPlayback && !showMusic && !showMusicWave && !showAnySound && problem == nil
    }

    @discardableResult func beginFirstLaunch() -> Bool {
        guard problem == nil, !defaults.bool(forKey: "hasLaunched") else { return false }
        defaults.set(true, forKey: "hasLaunched")
        return true
    }

    /// The offer in the notch leads to the setup window, which says what
    /// macOS will ask. Nothing is turned on before that.
    var onSetup: (() -> Void)?

    func requestPlayback() { if offersPlayback { onSetup?() } }

    /// The line in the open notch. The setup window shows what is left, and
    /// with several agents each one's tick.
    func connectFound() {
        let found = agents.unconnected
        if found.count == 1 { agents.connect(found) }
        onSetup?()
    }

    func declinePlayback() {
        guard offersPlayback else { return }
        declinedPlayback = true
        defaults.set(true, forKey: "declinedPlayback")
        onChange?()
    }

    var showsPlayback: Bool { showMusic || showAnySound }

    func turnOnPlayback() {
        guard !showsPlayback, problem == nil else { return }
        // Commit all choices before starting either monitor. No intermediate
        // state should create a separate music tap or another disclosure.
        showMusic = true
        defaults.set(true, forKey: "showMusic")
        if #available(macOS 14.2, *) {
            showAnySound = true
            defaults.set(true, forKey: "showAnySound")
            showNowPlaying = true
            defaults.set(true, forKey: "showNowPlaying")
        }
        enableMusicWave()
        startMusicIfEnabled()
        // One question at a time: first the players, then system audio.
        if let music, music.isAsking {
            soundWaits = true
            music.onAnswered = { [weak self] in
                guard let self, self.soundWaits else { return }
                self.soundWaits = false
                self.music?.onAnswered = nil
                self.syncSoundMonitoring()
            }
        }
        syncSoundMonitoring()
        onChange?()
    }

    private var soundWaits = false

    @Published private(set) var showNowPlaying: Bool
    private let otherPlayers: NowPlayingCards
    private var shownPlayback = NowPlayingCards.Playback()
    var nowPlayingCard: NowPlayingCard? { otherPlayers.card }
    var displaySound: SoundApp? { otherPlayers.app ?? sound }
    var cover: SongCover? { otherPlayers.covers.cover }
    var songTime: SongTime? { otherPlayers.playback.time }
    var songSkips: SongSkips? { otherPlayers.playback.skips }

    /// What the music view shows. Between two songs, players often report
    /// nothing or only sound, so the last one stays for a moment.
    private(set) var player: SongPlayer?
    private let songGap: Duration
    private let readerRest: Duration
    /// Takes the wave's levels to whichever music view is open.
    let openWave = OpenWave()
    private var gap: Task<Void, Never>?

    let output: SoundOutput?

    private func updatePlayer(holding: Bool = true) {
        output?.listen(displaySound != nil || song != nil)
        let next = SongPlayer(self)
        if holding, songGap > .zero, next?.hasTitle != true, var last = player, last.hasTitle {
            guard !last.held else { return }
            last.held = true
            player = last
            gap = Task { [weak self, songGap] in
                do { try await Task.sleep(for: songGap) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.updatePlayer(holding: false)
                self.schedulePublication()
            }
            return
        }
        gap?.cancel()
        gap = nil
        player = next
    }

    // A previous decision to measure levels didn't include reading titles.
    var offersNowPlaying: Bool {
        showAnySound && !showNowPlaying && defaults.object(forKey: "showNowPlaying") == nil &&
            !declinedPlayback && problem == nil
    }

    func requestNowPlaying() {
        guard offersNowPlaying else { return }
        toggleNowPlaying()
    }

    func declineNowPlaying() {
        guard offersNowPlaying else { return }
        defaults.set(false, forKey: "showNowPlaying")
        onChange?()
    }

    func toggleNowPlaying() {
        guard showAnySound else { return }
        showNowPlaying.toggle()
        defaults.set(showNowPlaying, forKey: "showNowPlaying")
        syncSoundMonitoring()
        onChange?()
    }

    func controlNowPlaying(_ token: UUID) {
        guard showAnySound, showNowPlaying else { return }
        otherPlayers.perform(.playPause, token)
    }

    func skipSong(_ command: MusicCommand, _ token: UUID) {
        guard showAnySound, showNowPlaying else { return }
        otherPlayers.perform(command, token)
    }

    private func updateOtherPlayers() {
        syncReader() // Reads before a sound can use it.
        otherPlayers.update(sound: sound, song: song, monitor: soundMonitor)
        updatePlayer()
        syncReader() // The last card may just have gone.
    }

    @Published private(set) var showAnySound: Bool
    private(set) var sound: SoundApp?
    private var titled: MusicTrack?
    private var titleStart = ContinuousClock.now
    let soundMonitor: SoundMonitor

    private(set) var systemAsleep = false
    private var soundDisplayAvailable = false

    func setSoundDisplay(available: Bool) {
        guard soundDisplayAvailable != available else { return }
        soundDisplayAvailable = available
        syncSoundMonitoring()
    }

    private func syncSoundMonitoring() {
        // Only the instance holding this profile's receiver lock gets paths.
        let enabled = paths != nil && showAnySound && !soundWaits && !hideNotch && soundDisplayAvailable && !systemAsleep
        readerAllowed = enabled && showNowPlaying
        syncReader()
        // Turned off or asleep: no title outlives its reader.
        defer { if !enabled || !showNowPlaying { updatePlayer(holding: false) } }
        guard enabled != soundMonitor.active else { return }
        if enabled {
            soundMonitor.changed = { [weak self] in self?.setSound($0) }
            soundMonitor.accessChanged = { [weak self] access in
                guard self?.soundMonitor.active == true else { return }
                self?.updateAudioAccess(access)
            }
            syncSoundTitle()
            soundMonitor.enable()
        } else {
            soundMonitor.disable()
            setSound(nil)
        }
    }

    /// The reader is a helper process. It starts with the first sound, which
    /// is long before a card can show, and rests when nothing is left to read.
    private var readerAllowed = false
    private var resting: Task<Void, Never>?

    private func syncReader() {
        let needed = soundMonitor.hasOutputs || sound != nil || song != nil || otherPlayers.card != nil
        guard readerAllowed, !needed else {
            resting?.cancel()
            resting = nil
            otherPlayers.listen(readerAllowed)
            return
        }
        guard otherPlayers.listening, resting == nil else { return }
        resting = Task { [weak self, readerRest] in
            do { try await Task.sleep(for: readerRest) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.resting = nil
            self.otherPlayers.listen(false)
        }
    }

    private func syncSoundTitle() {
        soundMonitor.title(titled, since: titleStart, playingApps: music?.playingApps ?? [])
    }

    func toggleAnySound() {
        showAnySound.toggle()
        defaults.set(showAnySound, forKey: "showAnySound")
        if !showAnySound && !showMusicWave { audioHelp = nil }
        // Detach legacy sampling before discovery can deliver a client.
        if showAnySound { onChange?() }
        syncSoundMonitoring()
        if !showAnySound { onChange?() }
    }

    func setSound(_ app: SoundApp?) {
        let track = app == nil ? titled : nil
        guard sound != app || song != track else { return }
        sound = app
        song = track
        updateOtherPlayers()
        schedulePublication()
    }

    @Published private(set) var showMusic: Bool
    @Published private(set) var showMusicWave: Bool
    @Published private(set) var chromeWaveEnabled: Bool
    @Published private var musicHelpSource: MusicSource?
    var musicPermissionHelp: String? {
        musicHelpSource.map { "Allow \($0.applicationName) in System Settings → Privacy & Security → Automation → Arrive." }
    }
    private(set) var song: MusicTrack?
    private var music: MusicMonitor?
    private var spotifyDenied = false
    // Shared by music-only and all-app taps for this run. Silence on a
    // newly opened stream cannot invalidate evidence from another app.
    private var heardAudio = false
    private var audioHelp: PlaybackHelp?
    private var pendingSettings: PlaybackHelp?

    var playbackHelp: [PlaybackHelp] {
        var result: [PlaybackHelp] = []
        if showMusic && spotifyDenied { result.append(.spotifyDenied) }
        if let audioHelp, showAnySound || showMusicWave { result.append(audioHelp) }
        return result
    }

    func updateAudioAccess(_ access: AudioCaptureAccess) {
        let next: PlaybackHelp?
        switch access {
        case .noEvidence:
            return
        case .receiving:
            heardAudio = true
            next = nil
        case .denied:
            heardAudio = false
            next = .audioDenied
        case .unverified:
            guard !heardAudio, audioHelp != .audioDenied else { return }
            next = .checkAudio
        }
        guard next != audioHelp else { return }
        audioHelp = next
        schedulePublication()
    }

    @discardableResult
    func openPlaybackSettings(_ issue: PlaybackHelp, open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard playbackHelp.contains(issue) else { return false }
        guard open(issue.settingsURL) else {
            showNotice(issue.instructions)
            return false
        }
        pendingSettings = issue
        return true
    }

    // Recheck once after an explicit visit, never every time a player
    // reports metadata or the pointer crosses the notch.
    func leftPrivacySettings(retryWave: () -> Void) {
        guard let issue = pendingSettings else { return }
        pendingSettings = nil
        if issue == .spotifyDenied {
            if playbackHelp.contains(issue) { music?.recheckDeniedAccess() }
            return
        }
        // There may be no active source to retry. Retire stale help now
        // and let the next tap establish access, even if it starts later.
        guard audioHelp != nil, showAnySound || showMusicWave else { return }
        heardAudio = false
        audioHelp = nil
        schedulePublication()
        if showAnySound { soundMonitor.retry() }
        else { retryWave() }
    }

    func startMusicIfEnabled() {
        guard showMusic else { return }
        let monitor = music ?? MusicMonitor()
        music = monitor
        monitor.onChange = { [weak self] in self?.setSong($0) }
        monitor.onDenied = { [weak self] source in
            guard let self, showMusic else { return }
            if source == .spotify { spotifyDenied = true }
            musicHelpSource = source
            schedulePublication()
        }
        monitor.onAccessRestored = { [weak self] source in
            guard let self else { return }
            if source == .spotify { spotifyDenied = false }
            if musicHelpSource == source { musicHelpSource = nil }
            schedulePublication()
        }
        monitor.start(paths: paths)
    }

    func toggleMusic() {
        showMusic.toggle()
        defaults.set(showMusic, forKey: "showMusic")
        if showMusic {
            startMusicIfEnabled()
            schedulePublication()
        } else {
            spotifyDenied = false
            clearWaveSettings()
            music?.stop()
            dismissMusicHelp()
            setSong(nil)
            updatePlayer(holding: false)
            onChange?()
        }
    }

    func toggleMusicWave() {
        guard showMusic else { return }
        if !showMusicWave { confirmMusicWave(); return }
        clearWaveSettings()
        updatePlayerWave()
        onChange?()
    }

    /// Also for a held song, which waits for the next one otherwise.
    private func updatePlayerWave() {
        guard let player else { return }
        self.player?.wave = showsWave(song: player.song, sound: player.sound)
    }

    private func clearWaveSettings() {
        showMusicWave = false
        chromeWaveEnabled = false
        defaults.removeObject(forKey: "showMusicWave")
        defaults.removeObject(forKey: "chromeWaveEnabled")
        if !showAnySound { audioHelp = nil }
    }

    // Older versions disclosed only native player output. Preserve that
    // choice without silently expanding the tap to every Chrome tab.
    func confirmMusicWave() {
        guard showMusic else { return }
        enableMusicWave()
        updatePlayerWave()
        onChange?()
    }

    private func enableMusicWave() {
        showMusicWave = true
        chromeWaveEnabled = true
        defaults.set(true, forKey: "showMusicWave")
        defaults.set(true, forKey: "chromeWaveEnabled")
    }

    func dismissMusicHelp() {
        if musicHelpSource == .spotify { spotifyDenied = false }
        musicHelpSource = nil
        schedulePublication()
    }

    func setSong(_ value: MusicTrack?) {
        // A second player can start or stop while the winning title stays put.
        if let start = music?.currentStart ?? value?.browser?.since {
            titleStart = start
        } else if titled?.source != value?.source || titled?.isPlaying != value?.isPlaying {
            titleStart = .now
        }
        titled = value
        if soundMonitor.active { syncSoundTitle() }
        setSound(soundMonitor.current)
    }

    func musicCommand(_ command: MusicCommand) {
        guard showMusic, song?.canControl == true, song == music?.current else { return }
        music?.control(command)
    }

    private(set) var stopwatch: StopwatchState?
    private var stopwatchFile: PrivateStateFile? {
        paths.map { PrivateStateFile(directory: $0.directory, kind: .stopwatch) }
    }

    // Group members, problems and pending work come first on both surfaces.
    var stopwatchInsertionIndex: Int {
        visible.firstIndex { priority($0, store.group?.members ?? []) == 4 } ?? visible.count
    }

    func startStopwatch(at now: Date = .now) {
        guard stopwatch == nil else { return }
        saveStopwatch(StopwatchState(at: now))
    }

    func toggleStopwatch(at now: Date = .now) {
        guard var state = stopwatch else { return }
        state.toggle(at: now)
        saveStopwatch(state)
    }

    func resetStopwatch() { saveStopwatch(nil) }

    private func saveStopwatch(_ value: StopwatchState?) {
        do {
            if let value { try stopwatchFile?.write(JSONEncoder().encode(value)) }
            else { try stopwatchFile?.clear() }
            stopwatch = value
            schedulePublication()
        } catch {
            showNotice("Couldn’t save the stopwatch. Check the Arrive folder’s permissions.")
        }
    }

    /// Inert until the app starts it.
    let updates: Updates

    private(set) var clocks: ClockEngine?
    private let ringer = ClockRinger()
    private var missed: [ActivityKey: Date] = [:]
    var onRingChange: (() -> Void)?
    var ringing: ClockRing? { ringer.current }
    var clockCount: Int { clocks?.pending.count ?? 0 }
    var runningJobCount: Int { active.lazy.filter { !$0.isClock }.count }
    var preventingIdleSleep: Bool { sleepAssertion != 0 }
    var hasWorkForIdleSleep: Bool { store.hasLiveJobs(excluding: "arrive.alarm") }

    func missedEnd(_ key: ActivityKey) -> Date? { missed[key] }

    func installClocks(_ engine: ClockEngine, play: (() -> Void)? = nil) throws {
        clocks?.stop()
        clocks = engine
        ringer.play = play
        ringer.changed = { [weak self] in
            self?.onRingChange?()
            self?.schedulePublication()
        }
        engine.onError = { [weak self] error in
            if case ClockError.invalidFile = error {
                self?.showNotice("Saved timers and alarms were damaged and have been cleared. You can set new ones.")
            } else {
                self?.showNotice("Couldn’t save timers and alarms.")
            }
        }
        engine.onSnapshot = { [weak self] item, activity, delivery in
            guard let self else { return }
            do {
                if delivery == .missed { missed[item.key] = item.end }
                guard try accept(activity), activity.state == .succeeded else { return }
                let time = ClockText.time(item.end)
                let subtitle = delivery == .wake ? "Was set for \(time)" : (item.kind == .alarm ? time : nil)
                ringer.enqueue(ClockRing(key: item.key, headline: item.kind == .timer ? "Done" : "Alarm",
                                         title: item.title, subtitle: subtitle))
                if notificationsOn { sendContent(clockNotification(item)) }
            } catch {
                showNotice("Couldn’t update this timer or alarm.")
            }
        }
        try engine.restore()
    }

    func startTimer(seconds: Int, label: String = "") throws {
        guard let clocks else { throw HubError.disconnected }
        try clocks.timer(seconds: seconds, label: label)
    }

    func startAlarm(hour: Int, minute: Int, label: String = "") throws {
        guard let clocks else { throw HubError.disconnected }
        try clocks.alarm(hour: hour, minute: minute, label: label)
    }

    func cancelClock(_ key: ActivityKey) {
        guard clocks?.pending.contains(where: { $0.key == key }) == true else { return }
        do { try clocks?.cancel(id: key.id) }
        catch { showNotice("Couldn’t cancel. Check the Arrive folder’s permissions.") }
    }

    func stopRinging() {
        if let key = ringing?.key { ringer.dismiss([key]) }
    }

    func clockNotification(_ item: ClockItem) -> UNNotificationContent {
        let message = UNMutableNotificationContent()
        message.title = item.kind == .timer ? "Timer done" : "Alarm"
        message.body = item.title
        message.sound = nil
        return message
    }

    var quitWarning: String? {
        guard let pending = clocks?.pending, let first = pending.first else { return nil }
        let kind = first.kind == .alarm ? "alarm" : "timer"
        let others = switch pending.count {
        case 1: ""
        case 2: " and 1 other"
        default: " and \(pending.count - 1) others"
        }
        return "Your \(kind) for \(ClockText.time(first.end))\(others) won't ring while it's closed."
    }

    var onChange: (() -> Void)?
    var onAlert: ((HubAlert) -> Void)?
    let agents: AgentHub
    var emptyDescription: String {
        let music = showMusic || showAnySound
        if agents.enabled.isEmpty {
            return music ? "Downloads, music and timers go live in your notch." :
                "Downloads and timers go live in your notch."
        }
        return music ? "Agents, downloads, music and timers go live in your notch." :
            "Agents, downloads and timers go live in your notch."
    }
    var onEvent: ((NotchEvent) -> Void)?
    var cliURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("arrivectl")

    init(defaults: UserDefaults = .standard, musicMonitor: MusicMonitor? = nil,
         soundMonitor: SoundMonitor? = nil,
         nowPlaying: NowPlayingProviding? = nil,
         browserDownloads: BrowserDownloads? = nil,
         // The app says yes. A test would hear what this Mac really downloads.
         downloadsAtFirst: Bool = false,
         soundOutput: SoundOutput? = nil,
         agentTracker: AgentTracker? = nil, agentConnection: AgentConnection = AgentConnection(), songGap: Duration = .milliseconds(1500),
         readerRest: Duration = .seconds(30), updates: Updates? = nil,
         clock: @escaping () -> TimeInterval = { HubModel.uptime }) {
        self.defaults = defaults
        self.updates = updates ?? Updates(defaults: defaults)
        let tracker = agentTracker ?? AgentTracker()
        agents = AgentHub(defaults: defaults, tracker: tracker, connection: agentConnection)
        self.soundMonitor = soundMonitor ?? SoundMonitor(input: SoundCapture())
        otherPlayers = NowPlayingCards(provider: nowPlaying ?? NowPlayingAdapter())
        self.songGap = songGap
        self.readerRest = readerRest
        self.browserDownloads = browserDownloads ?? BrowserDownloads()
        showShelf = defaults.object(forKey: "showShelf") as? Bool ?? true
        showBrowserDownloads = defaults.object(forKey: "showBrowserDownloads") as? Bool ?? downloadsAtFirst
        downloadFolders = (defaults.array(forKey: "downloadFolders") ?? []).compactMap { $0 as? String }
            .filter { $0.hasPrefix("/") }.prefix(Self.mostDownloadFolders).map { URL(fileURLWithPath: $0, isDirectory: true) }
        output = soundOutput
        showNowPlaying = defaults.bool(forKey: "showNowPlaying")
        declinedPlayback = defaults.bool(forKey: "declinedPlayback")
        if #available(macOS 14.2, *) { showAnySound = defaults.bool(forKey: "showAnySound") }
        else { showAnySound = false }
        music = musicMonitor
        let musicEnabled = defaults.bool(forKey: "showMusic")
        showMusic = musicEnabled
        let waveEnabled = musicEnabled && defaults.bool(forKey: "showMusicWave")
        showMusicWave = waveEnabled
        chromeWaveEnabled = waveEnabled && defaults.bool(forKey: "chromeWaveEnabled")
        if !waveEnabled { defaults.removeObject(forKey: "chromeWaveEnabled") }
        if !musicEnabled { defaults.removeObject(forKey: "showMusicWave") }
        self.clock = clock
        showDownloadFileNames = defaults.object(forKey: "showDownloadFileNames") as? Bool ?? true
        hideNotch = defaults.bool(forKey: "notchHidden")
        keepAwake = defaults.bool(forKey: "keepAwake")
        notificationsOn = defaults.bool(forKey: "notificationsOn")
        tracker.isGrouped = { [weak self] key in self?.store.group?.agentStates[key] == .running }
        agents.onChange = { [weak self] in self?.agentsChanged() }
        agents.onEvent = { [weak self] event in
            guard let self else { return }
            // The group owns completion, even when muted. Requests for
            // input always follow the ordinary agent alert path.
            if event.kind == .agentFinished, let key = event.key, self.inGroup(key) { return }
            self.onEvent?(event)
        }
        self.soundMonitor.outputsChanged = { [weak self] in
            guard let self else { return }
            self.syncReader()
            guard self.showNowPlaying, self.displaySound != nil else { return }
            let old = self.otherPlayers.playback
            self.updateOtherPlayers()
            if old != self.otherPlayers.playback { self.schedulePublication() }
        }
        shelf.onChange = { [weak self] in self?.schedulePublication() }
        self.updates.onChange = { [weak self] in self?.schedulePublication() }
        self.updates.onNews = { [weak self] in self?.onEvent?(NotchEvent(update: $0)) }
        self.updates.onNotice = { [weak self] in self?.showNotice($0) }
        self.browserDownloads.more = downloadFolders
        self.browserDownloads.chrome = { [weak self] in
            self?.store.records.values.filter { $0.activity.source == DownloadInfo.source }
                .map { .init(title: $0.activity.title, start: $0.activity.startedAt, total: $0.activity.download?.total,
                             end: $0.activity.state == .running ? nil : $0.activity.effectiveEnd) } ?? []
        }
        self.browserDownloads.isAwaited = { [weak self] in self?.inGroup($0) == true }
        self.browserDownloads.onActivity = { [weak self] in _ = try? self?.accept($0) }
        self.browserDownloads.onBrowser = { [weak self] in self?.schedulePublication() }
        self.browserDownloads.onWithdraw = { [weak self] in self?.dismiss([$0]) }
        output?.onChange = { [weak self] in
            self?.updatePlayer()
            self?.schedulePublication()
        }
        otherPlayers.covers.onChange = { [weak self] in
            self?.updatePlayer()
            self?.schedulePublication()
        }
        otherPlayers.onChange = { [weak self] in
            guard let self else { return }
            self.updateOtherPlayers()
            // A new reading of the time that agrees with the clock is no news.
            if self.shownPlayback != self.otherPlayers.playback { self.schedulePublication() }
        }
    }

    nonisolated static var uptime: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    private(set) var visible: [ActivityRecord] = []
    private(set) var active: Set<ActivityKey> = []

    private func indexRows(_ next: HubStore) {
        let members = next.group?.members ?? []
        visible = next.records.values.sorted {
            let a = $0.activity, b = $1.activity
            let priorities = (priority($0, members), priority($1, members))
            if priorities.0 != priorities.1 { return priorities.0 < priorities.1 }
            if priorities.0 == 3, let end = a.eta, let other = b.eta, end != other {
                return end < other
            }
            if a.startedAt != b.startedAt { return a.startedAt > b.startedAt }
            return (a.source, a.id) < (b.source, b.id)
        }
        active = Set(visible.compactMap {
            !$0.isLost && $0.activity.state == .running ? $0.activity.key : nil
        })
    }

    private func priority(_ record: ActivityRecord, _ members: Set<ActivityKey>) -> Int {
        if members.contains(record.activity.key) { return 0 }
        if record.isLost || record.activity.state == .failed { return 1 }
        if record.activity.state == .running { return record.activity.key.isClock ? 3 : 2 }
        return 4
    }

    func inGroup(_ key: ActivityKey) -> Bool { store.group?.members.contains(key) == true }

    // Keep activity liveness, power management and duration history
    // independent from turns, which have no activity heartbeat.
    var selectable: Set<ActivityKey> {
        active.union(agents.rows.lazy.filter(\.isActive).map(\.groupKey))
    }
    var selected: Set<ActivityKey> { selectable.subtracting(excluded) }

    private func agentsChanged() {
        defer { schedulePublication() }
        if !excluded.isEmpty { excluded.formIntersection(selectable) }
        guard let group = store.group, !group.agentStates.isEmpty, !group.isSettled else { return }
        let rows = Dictionary(uniqueKeysWithValues: agents.rows.map { ($0.groupKey, $0.state) })
        var outcomes = [ActivityKey: ActivityState]()
        for (key, prior) in group.agentStates where prior == .running {
            switch rows[key] {
            case .working, .waiting, .quiet: continue
            case .finished: outcomes[key] = .succeeded
            case .failed: outcomes[key] = .failed
            // An interrupted, expired or disconnected turn
            // cannot become a success on a later prompt.
            case .stopped, nil: outcomes[key] = .cancelled
            }
        }
        guard !outcomes.isEmpty else { return }
        var next = store
        guard next.settleAgentTurns(outcomes) else { return }
        update(next)
        if let current = store.group, current.readyCount > group.readyCount,
           !current.isSettled, agents.waiting.isEmpty {
            onEvent?(NotchEvent(group: current, model: self))
        }
    }

    var clearable: [ActivityKey] {
        visible.compactMap {
            !inGroup($0.activity.key) && $0.activity.state != .running ? $0.activity.key : nil
        }
    }

    var showNotch: Bool {
        guard !hideNotch, !visible.isEmpty else { return false }
        return !active.isEmpty || visible.contains(where: { $0.isLost }) || clock() - lastEvent < 7
    }

    @discardableResult
    func accept(_ activity: Activity) throws -> Bool {
        var next = store
        guard try next.apply(activity, now: clock()) else { return false }
        // Use arrival order, never arguments or paths, to distinguish identical titles.
        let prior = store.records[activity.key]?.activity
        if prior == nil, activity.key.isClock { excluded.insert(activity.key) }
        if next.records[activity.key] != nil {
            trackDuration(activity, first: prior == nil)
            if prior.map({ title(for: $0) }) != title(for: activity) {
                if let prior { forgetRun(prior) }
                rememberRun(activity)
            }
        }
        let heartbeat = activity.state == .running && active.contains(activity.key)
        if heartbeat, let prior, prior.title == activity.title, (activity.key.isClock || prior.progress == activity.progress),
           prior.eta == activity.eta, prior.action == activity.action, prior.download == activity.download {
            // The receiver clock and sequence still advance, including in
            // the visible index. No presentation field changed.
            store = next
            if let i = visible.firstIndex(where: { $0.activity.key == activity.key }),
               let row = next.records[activity.key] { visible[i] = row }
            if quietUntil[activity.key] != nil { reportMilestone(activity, first: false) }
            return true
        }
        update(next, visibleChange: next.records[activity.key] != nil, heartbeat: heartbeat && !activity.key.isClock ? activity.key : nil,
               clockEnding: activity.key.isClock && activity.state == .succeeded)
        if activity.state == .running {
            reportMilestone(activity, first: prior == nil)
        } else {
            quietUntil[activity.key] = nil
            reportedQuarter[activity.key] = nil
            // Only the final outcome has a group alert. Show intermediate
            // successes locally without producing another notification.
            if activity.state == .succeeded, !isQuickDownload(activity), let group = store.group,
               group.members.contains(activity.key), !group.isSettled, agents.waiting.isEmpty {
                onEvent?(NotchEvent(group: group, model: self))
            }
        }
        return true
    }

    // A command's estimate is fixed at start. Parallel completions may teach
    // the next run, but never move the finish line on a live countdown.
    private func trackDuration(_ job: Activity, first: Bool) {
        guard job.key.terminalSource != nil, job.startedAt >= learningSince,
              let history, let paths else { return }
        guard job.progress == nil, job.eta == nil, job.state == .running || job.state == .succeeded else {
            timedRuns[job.key] = nil
            return
        }
        // The first accepted snapshot can also be a success after reconnect.
        // Read the local digest once, never on heartbeats or animation frames.
        if first, let digest = RunContext.read(for: job.key, paths: paths) {
            timedRuns[job.key] = TimedRun(digest: digest, usual: history.usualDuration(for: digest))
        }
        if job.state == .succeeded, let run = timedRuns.removeValue(forKey: job.key) {
            history.record(success: job.updatedAt.timeIntervalSince(job.startedAt), for: run.digest)
        }
    }

    func usualDuration(for key: ActivityKey) -> TimeInterval? {
        guard active.contains(key) else { return nil }
        return timedRuns[key]?.usual
    }

    func clearTimeEstimates() {
        guard let history else { return }
        do {
            try history.clear()
            // Exclude commands that were already running from the fresh history.
            timedRuns.removeAll()
            schedulePublication()
            showNotice("Time estimates cleared. Arrive will learn from new commands.")
        } catch {
            showNotice("Couldn’t clear time estimates. Check the Arrive folder’s permissions.")
        }
    }

    private static let downloadDelay: TimeInterval = 5

    private func isQuickDownload(_ job: Activity) -> Bool {
        // A completed job may arrive much later when the host reconnects.
        job.isDownload && job.download?.isLarge != true
            && job.effectiveEnd.timeIntervalSince(job.startedAt) < Self.downloadDelay
    }

    private func reportMilestone(_ job: Activity, first: Bool) {
        guard !job.key.isClock, active.contains(job.key), job.key.terminalSource != .zsh else { return }
        let start: Bool
        if job.isDownload {
            start = reportedQuarter[job.key] == nil
            if start {
                let now = clock()
                let elapsed = max(0, job.updatedAt.timeIntervalSince(job.startedAt))
                let due = min(quietUntil[job.key] ?? .infinity, now + Self.downloadDelay - elapsed)
                if job.download?.isLarge != true, due > now {
                    quietUntil[job.key] = due
                    return
                }
                quietUntil[job.key] = nil
            }
        } else {
            guard job.progress != nil else { return }
            start = first
        }
        // A single update can cross multiple thresholds. Show the actual
        // value once and never treat a running 100% snapshot as success.
        let quarter = min(3, Int((job.progress ?? 0) * 4))
        guard start || quarter > reportedQuarter[job.key, default: 0] else { return }
        reportedQuarter[job.key] = quarter
        onEvent?(NotchEvent(running: job, progress: job.progress, model: self))
    }

    private func update(_ next: HubStore, visibleChange: Bool = true, heartbeat: ActivityKey? = nil,
                        clockEnding: Bool = false) {
        var updated = next
        let alerts = updated.takeAlerts()
        if visibleChange {
            // An already live job retains its priority and start time.
            if let heartbeat, let row = updated.records[heartbeat],
               let i = visible.firstIndex(where: { $0.activity.key == heartbeat }) {
                visible[i] = row
            } else {
                indexRows(updated)
                if !excluded.isEmpty { excluded.formIntersection(selectable) }
            }
            lastEvent = clock()
        }
        store = updated
        refreshPower()
        if visibleChange { schedulePublication() }
        for candidate in alerts {
            guard let alert = deliverableAlert(candidate) else { continue }
            onEvent?(NotchEvent(alert, model: self))
            onAlert?(alert)
            if notificationsOn {
                let sound = ringing == nil && !clockEnding
                sendContent(notificationContent(for: alert, sound: sound))
            }
        }
        if timer == nil {
            let pulse = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            pulse.tolerance = 0.1
            RunLoop.main.add(pulse, forMode: .common)
            timer = pulse
        }
    }

    private func deliverableAlert(_ alert: HubAlert) -> HubAlert? {
        switch alert {
        case .succeeded(let job) where job.key.isClock || job.key.terminalSource == .zsh || isQuickDownload(job):
            // Automatic successes still count toward the group.
            return nil
        case .allReady where !groupAlertsOn:
            return nil
        case .groupIncomplete(_, let failure) where !groupAlertsOn:
            // A failure that settles a group is bundled into its summary.
            // Muting that summary must still deliver the individual failure.
            return failure.map(HubAlert.failed)
        default:
            return alert
        }
    }

    // Only display invalidation is batched. Reads and alert delivery always
    // see the latest accepted sequence, even between two display callbacks.
    private func schedulePublication() {
        guard !publication.running else { return }
        guard let screen = NSScreen.main else {
            publish()
            return
        }
        publication.start(on: screen) { [weak self] in self?.publish() }
    }

    private func publish() {
        publication.stop()
        shownPlayback = otherPlayers.playback
        objectWillChange.send()
        onChange?()
    }

    func tick() {
        let now = clock()
        // A previously dismissed lost job can reconnect without a visible row.
        // Its heartbeat must still expire and release the idle-sleep assertion.
        if store.hasLiveJobs {
            var next = store
            // In-process clocks cannot disconnect. After a blocked run loop
            // the deadline and liveness callbacks may arrive in either order.
            let local = Set(clocks?.pending.map(\.key) ?? [])
            if next.tick(now: now, local: local) { update(next, visibleChange: next.records != store.records) }
        }
        for (key, due) in quietUntil where due <= now {
            if let row = store.records[key], active.contains(key) {
                reportMilestone(row.activity, first: false)
            } else { quietUntil[key] = nil }
        }
        if lastEvent.isFinite && now - lastEvent >= 7 {
            lastEvent = -.infinity
            if active.isEmpty { onChange?() }
        }
        if !store.hasLiveJobs && !lastEvent.isFinite {
            timer?.invalidate()
            timer = nil
        }
    }

    func title(for job: Activity) -> String {
        job.isDownload && !showDownloadFileNames ? "Download" : job.title
    }

    private func rememberRun(_ job: Activity) {
        let name = title(for: job)
        var runs = runsByTitle[name] ?? TitleRuns()
        runs.visible += 1
        runs.latest += 1
        runsByTitle[name] = runs
        runNumbers[job.key] = runs.latest
    }

    private func forgetRun(_ job: Activity) {
        runNumbers.removeValue(forKey: job.key)
        let name = title(for: job)
        guard var runs = runsByTitle[name] else { return }
        runs.visible -= 1
        runsByTitle[name] = runs.visible > 0 ? runs : nil
    }

    func runNumber(_ job: Activity) -> Int? {
        guard let runs = runsByTitle[title(for: job)], runs.latest > 1 else { return nil }
        return runNumbers[job.key]
    }

    func displayName(_ job: Activity) -> String {
        let name = title(for: job)
        guard let number = runNumber(job) else { return name }
        return "\(name), run \(number)"
    }

    // These commands are scoped to the key panel. No global key monitor.
    func handlePanelCommand(_ input: String) -> Bool {
        switch input {
        case "\r", "\u{3}":
            guard store.group == nil && selected.count >= 2 else { return false }
            waitForSelection()
        case "d":
            guard store.group != nil else { return false }
            dismissGroup()
        case "k":
            guard !clearable.isEmpty else { return false }
            dismiss(clearable)
        default: return false
        }
        return true
    }

    func toggleJob(_ key: ActivityKey) {
        guard store.group == nil, selectable.contains(key) else { return }
        if !excluded.insert(key).inserted { excluded.remove(key) }
        schedulePublication()
    }

    func waitForSelection() { waitForJobs(selected) }

    /// The hover list can be frozen mid-spring. Never sweep in a new arrival
    /// or silently shrink the selection if a displayed job just finished.
    func waitForJobs(_ keys: Set<ActivityKey>) {
        var next = store
        let turns = keys.filter(\.isAgentTurn)
        guard keys.isSubset(of: selected), next.startGroup(keys.subtracting(turns), agentTurns: turns) else { return }
        groupAlertsOn = true
        excluded = active.filter(\.isClock)
        update(next)
    }

    func toggleGroupAlerts() {
        guard store.group?.isSettled == false else { return }
        groupAlertsOn.toggle()
        schedulePublication()
    }

    func dismissGroup() {
        var next = store
        next.dismissGroup()
        update(next)
    }

    func dismiss(_ keys: [ActivityKey]) {
        var next = store
        var dismissed = Set<ActivityKey>()
        for key in keys where !inGroup(key) {
            guard let record = next.records[key], record.isLost || record.activity.state != .running else { continue }
            next.dismiss(key)
            dismissed.insert(key)
            missed[key] = nil
            quietUntil[key] = nil
            reportedQuarter.removeValue(forKey: key)
            timedRuns[key] = nil
            revealable[key] = nil
            browserDownloads.forget(key)
            origins[key] = nil
            forgetRun(record.activity)
            if key.terminalSource == .run { ErrorTail.remove(id: key.id, paths: paths) }
        }
        ringer.dismiss(dismissed)
        update(next)
    }

    func toggleNotch() {
        hideNotch.toggle()
        defaults.set(hideNotch, forKey: "notchHidden")
        syncSoundMonitoring()
        onChange?()
    }

    func toggleDownloadFileNames() {
        let downloads = visible.map(\.activity).filter(\.isDownload)
        for job in downloads { forgetRun(job) }
        showDownloadFileNames.toggle()
        defaults.set(showDownloadFileNames, forKey: "showDownloadFileNames")
        for job in downloads.reversed() { rememberRun(job) }
        onChange?()
    }

    func toggleAwake() {
        keepAwake.toggle()
        defaults.set(keepAwake, forKey: "keepAwake")
        refreshPower()
    }

    private func refreshPower() {
        let needed = keepAwake && hasWorkForIdleSleep
        if needed && sleepAssertion == 0 {
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Arrive is tracking active jobs" as CFString, &sleepAssertion)
            if result != kIOReturnSuccess {
                sleepAssertion = 0
                keepAwake = false
                defaults.set(false, forKey: "keepAwake")
                showNotice("Couldn’t prevent idle sleep.")
            }
        } else if !needed {
            releasePower()
        }
    }

    private func releasePower() {
        if sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    func stop() {
        // Closing Arrive is not a cancellation of every pending turn.
        agents.onChange = nil
        agents.onEvent = nil
        agents.stop()
        readerAllowed = false
        syncReader()
        soundMonitor.disable()
        browserDownloads.stop()
        updates.close()
        tidying?.cancel()
        shelf.onChange = nil
        shelf.clear()
        output?.listen(false)
        sound = nil
        gap?.cancel()
        player = nil
        music?.stop()
        clocks?.stop()
        ringer.stop()
        history?.flush()
        publication.stop()
        timer?.invalidate()
        timer = nil
        clearNotice?.cancel()
        releasePower()
    }

    func toggleNotifications() {
        if notificationsOn {
            setNotifications(false)
            return
        }
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            showNotice("Launch Arrive.app to turn on alerts.")
            return
        }
        Task {
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                setNotifications(granted)
                if !granted { showNotice("Allow Arrive in System Settings → Notifications.") }
            } catch {
                showNotice("Couldn’t enable alerts. Check notification settings.")
            }
        }
    }

    private func setNotifications(_ allowed: Bool) {
        notificationsOn = allowed
        defaults.set(allowed, forKey: "notificationsOn")
    }

    func testNotification() {
        guard notificationsOn, Bundle.main.bundleURL.pathExtension == "app" else {
            showNotice("Turn on notifications first.")
            return
        }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard notificationsOn else { return }
            guard settings.authorizationStatus == .authorized ||
                    settings.authorizationStatus == .provisional else {
                setNotifications(false)
                showNotice("Allow Arrive in System Settings → Notifications.")
                return
            }
            let message = UNMutableNotificationContent()
            message.title = "Arrive notification test"
            message.body = "You’ll get one alert when your group is ready."
            message.sound = .default
            do {
                try await center.add(UNNotificationRequest(identifier: "arrive.test", content: message, trigger: nil))
                showNotice("Test sent to macOS. Focus may silence the banner.")
            } catch {
                showNotice("Test failed. Check System Settings → Notifications.")
            }
        }
    }

    func notificationContent(for alert: HubAlert, sound: Bool = true) -> UNNotificationContent {
        // Notification Center retains banners. Keep file, repository and
        // workflow names confined to Arrive's transient UI.
        func bannerName(_ job: Activity) -> String {
            switch job.source {
            case DownloadInfo.source, DownloadInfo.localSource: return "Download"
            case "github.actions": return "GitHub Actions"
            default: return displayName(job)
            }
        }
        let content = UNMutableNotificationContent()
        content.sound = sound ? .default : nil
        switch alert {
        case .succeeded(let job):
            content.title = "Job finished"
            content.body = bannerName(job)
        case .failed(let job):
            content.title = "Job failed"
            content.body = bannerName(job)
        case .allReady(let count):
            content.title = count == 2 ? "Both ready" : "All ready"
            content.body = store.group?.agentStates.isEmpty == false
                ? (count == 2 ? "Both have finished." : "All \(count) have finished.")
                : "All \(count) jobs finished successfully."
        case .groupIncomplete(let group, let failure):
            content.title = failure.map { "\(bannerName($0)) failed" }
                ?? (group.hasLost ? "Group updates lost" : "Group incomplete")
            var parts = ["\(group.readyCount) of \(group.members.count) ready"]
            if group.hasFailure { parts.append("\(group.failedCount) failed") }
            if group.hasCancellation { parts.append("\(group.cancelledCount) cancelled") }
            if group.hasLost { parts.append("\(group.lostCount) lost") }
            content.body = parts.joined(separator: ", ")
            if failure == nil { content.sound = nil }
        }
        return content
    }

    private func sendContent(_ content: UNNotificationContent) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil
        )) { [weak self] error in
            if error != nil { Task { @MainActor in self?.showNotice("Notification unavailable. Check System Settings.") } }
        }
    }

    func showNotice(_ text: String) {
        clearNotice?.cancel()
        notice = text
        clearNotice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func copyExample() {
        guard let path = cliURL?.path else { return }
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(quoted + " run sleep 15", forType: .string)
        showNotice("Example copied. Paste it into Terminal to run it.")
    }

    /// Both jobs exercise the bundled wrapper and the real socket, even offline.
    func tryTwoJobs() {
        guard let cliURL, let paths, problem == nil, store.group == nil else { return }
        let alreadyRunning = !active.isEmpty
        for args in [["/bin/sleep", "12"], ["/bin/sh", "-c", "/bin/sleep 20"]] {
            let worker = Process()
            worker.executableURL = cliURL
            worker.arguments = ["run"] + args
            worker.environment = ["ARRIVE_HOME": paths.directory.path, "PATH": "/usr/bin:/bin",
                                  "ARRIVE_DISABLE_LEARNING": "1"]
            worker.standardInput = FileHandle.nullDevice
            worker.standardOutput = FileHandle.nullDevice
            worker.standardError = FileHandle.nullDevice
            do { try worker.run() }
            catch { showNotice("Couldn’t launch the bundled CLI."); return }
        }
        if alreadyRunning { showNotice("Two test jobs started. Select the jobs to wait for.") }
    }
}
