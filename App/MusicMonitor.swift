import AppKit
import ArriveIPC

enum MusicSource: Hashable, Sendable {
    case appleMusic, spotify, browser(MediaSite)

    static let native: [Self] = [.appleMusic, .spotify]

    var applicationName: String {
        switch self {
        case .appleMusic: "Apple Music"
        case .spotify: "Spotify"
        case .browser(let site): site.label
        }
    }

    var wave: WaveSource {
        switch self {
        case .appleMusic: .appleMusic
        case .spotify: .spotify
        case .browser(.youtube): .youtube
        case .browser(.youtubeMusic): .youtubeMusic
        }
    }

    var bundleID: String {
        switch self {
        case .appleMusic: "com.apple.Music"
        case .spotify: "com.spotify.client"
        case .browser: "com.google.Chrome"
        }
    }

    var isBrowser: Bool {
        if case .browser = self { return true }
        return false
    }

    var notification: Notification.Name? {
        switch self {
        case .appleMusic: .init("com.apple.Music.playerInfo")
        case .spotify: .init("com.spotify.client.PlaybackStateChanged")
        case .browser: nil
        }
    }

    @MainActor var runningPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { !$0.isTerminated && $0.isFinishedLaunching }?.processIdentifier
    }
}

enum MusicCommand: Equatable, Sendable { case previous, playPause, next }

struct MusicTrack: Equatable, Sendable {
    let source: MusicSource
    let title: String
    let artist: String
    let isPlaying: Bool
    let canControl: Bool
    // Equality deliberately includes connection, route and sequence. An old
    // button must not control a replacement with identical visible metadata.
    var browser: BrowserTrack?

    func controls(_ enabled: Bool) -> Self {
        Self(source: source, title: title, artist: artist, isPlaying: isPlaying, canControl: enabled, browser: browser)
    }
}

extension MusicTrack {
    init(browser: BrowserTrack) {
        self.init(source: .browser(browser.site), title: browser.title ?? "", artist: browser.artist ?? "",
                  isPlaying: browser.isPlaying, canControl: browser.canControl, browser: browser)
    }
}

@MainActor protocol BrowserPlayback: AnyObject {
    var onChange: ((BrowserTrack?) -> Void)? { get set }
    func start(paths: HubPaths)
    func stop()
    func perform(_ track: BrowserTrack)
}

extension BrowserMedia: BrowserPlayback {}

/// All metadata stays in memory. The distributed notification is advisory.
/// Only a separately verified process may receive an Apple Event.
@MainActor
final class MusicMonitor: NSObject {
    typealias SendEvent = @Sendable (MusicCommand?, MusicSource, pid_t) throws -> MusicTrack?
    typealias Authorize = @Sendable (MusicSource, pid_t) throws -> Void
    private let send: SendEvent
    private let authorize: Authorize
    private let recheck: Authorize
    private let observeSystem: Bool
    private var pendingConsent: [MusicSource: UUID] = [:] {
        didSet { if pendingConsent.isEmpty && !oldValue.isEmpty { onAnswered?() } }
    }
    var isAsking: Bool { !pendingConsent.isEmpty }
    var onAnswered: (() -> Void)?
    /// macOS asks about one player at a time.
    private let questions = DispatchQueue(label: "arrive.music.consent", qos: .userInitiated)
    private var allowed = Set<MusicSource>()
    private let running: (MusicSource) -> pid_t?
    private let now: () -> ContinuousClock.Instant
    private let browser: BrowserPlayback?
    private var web: BrowserTrack?
    private let timeout: Duration
    private let workspace: NotificationCenter
    private let distributed: DistributedNotificationCenter
    private var tracks: [MusicSource: MusicTrack] = [:]
    private var since: [MusicSource: ContinuousClock.Instant] = [:]
    private var qualifying: Set<MusicSource> = []
    private var expired = Set<MusicSource>()
    private var followUp: [MusicSource: MusicCommand] = [:]
    private var pids: [MusicSource: pid_t] = [:]
    private var denied = Set<MusicSource>()
    private var authorized = Set<MusicSource>()
    private var revisions: [MusicSource: Int] = [:]
    private var requests: [MusicSource: UUID] = [:]
    private var watchdogs: [MusicSource: Task<Void, Never>] = [:]
    private var expiry: Task<Void, Never>?
    private(set) var observing = false
    private(set) var current: MusicTrack?
    private(set) var currentStart: ContinuousClock.Instant?
    private(set) var playingApps = Set<String>()
    var onChange: ((MusicTrack?) -> Void)?
    var onDenied: ((MusicSource) -> Void)?
    var onAccessRestored: ((MusicSource) -> Void)?

    override convenience init() {
        self.init(running: { $0.runningPID }, browser: BrowserMedia(), observeSystem: true,
                  authorize: { try PlayerEvents.authorize($0, pid: $1) },
                  recheck: { try PlayerEvents.authorize($0, pid: $1, askUserIfNeeded: false) },
                  send: { try PlayerEvents.send($0, to: $1, pid: $2) })
    }

    init(running: @escaping (MusicSource) -> pid_t?,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         browser: BrowserPlayback? = nil,
         timeout: Duration = .seconds(2),
         observeSystem: Bool = false,
         authorize: @escaping Authorize = { _, _ in },
         recheck: @escaping Authorize = { _, _ in throw PlayerEvents.Failure.unavailable },
         send: @escaping SendEvent) {
        self.running = running
        self.observeSystem = observeSystem
        self.authorize = authorize
        self.recheck = recheck
        self.now = now
        self.browser = browser
        self.timeout = timeout
        self.send = send
        workspace = NSWorkspace.shared.notificationCenter
        distributed = .default()
        super.init()
    }

    func start(paths: HubPaths? = nil) {
        guard !observing else { return }
        observing = true
        if let browser, let paths {
            browser.onChange = { [weak self] track in
                guard let self, self.observing else { return }
                self.web = track
                self.publish()
            }
            browser.start(paths: paths)
        }
        guard observeSystem else { reconcile(); return }
        for source in MusicSource.native {
            guard let name = source.notification else { continue }
            distributed.addObserver(self, selector: #selector(notification(_:)), name: name,
                                    object: nil, suspensionBehavior: .coalesce)
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didWakeNotification] {
            workspace.addObserver(self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
        reconcile()
    }

    func stop() {
        guard observing else { return }
        observing = false
        distributed.removeObserver(self)
        workspace.removeObserver(self)
        browser?.onChange = nil
        browser?.stop()
        web = nil
        for task in watchdogs.values { task.cancel() }
        watchdogs.removeAll()
        requests.removeAll()
        pendingConsent.removeAll()
        allowed.removeAll()
        pids.removeAll()
        tracks.removeAll()
        since.removeAll()
        expired.removeAll()
        followUp.removeAll()
        qualifying.removeAll()
        revisions.removeAll()
        denied.removeAll()
        authorized.removeAll()
        publish()
    }

    @objc private func workspaceChanged(_ note: Notification) {
        if note.name == NSWorkspace.didWakeNotification { reconcile(); return }
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              MusicSource.native.contains(where: { $0.bundleID == app.bundleIdentifier }) else { return }
        reconcile()
    }

    func reconcile() {
        guard observing else { return }
        for source in MusicSource.native { reconcile(source) }
        publish()
    }

    // A Settings return must never prompt, including for another player
    // that happened to launch while Settings was open.
    func recheckDeniedAccess() {
        guard observing, denied.contains(.spotify) else { return }
        reconcile(.spotify, recheckAccess: true)
        publish()
    }

    private func reconcile(_ source: MusicSource, recheckAccess: Bool = false) {
        let pid = running(source)
        if pid != pids[source] {
            forget(source)
            pids[source] = pid
        } else if !recheckAccess { return }
        if let pid { checkPermission(source, pid: pid) }
    }

    private func recordDenial(_ error: Error, for source: MusicSource) {
        guard let failure = error as? PlayerEvents.Failure,
              failure == .denied || (source == .appleMusic && failure == .needsConsent) else { return }
        if denied.insert(source).inserted { onDenied?(source) }
    }

    // The user may take longer than two seconds to decide. Never wait for
    // consent on the main thread or let it consume the player query deadline.
    private func checkPermission(_ source: MusicSource, pid: pid_t) {
        let recovering = denied.contains(source)
        guard !recovering || source == .spotify, pendingConsent[source] == nil else { return }
        let permission = recovering ? recheck : authorize
        let token = UUID()
        pendingConsent[source] = token
        (recovering ? .global(qos: .userInitiated) : questions).async { [weak self] in
            let result = Result { try permission(source, pid) }
            DispatchQueue.main.async { [weak self] in
                guard let self, observing, pendingConsent[source] == token else { return }
                pendingConsent[source] = nil
                guard running(source) == pid else { reconcile(source); publish(); return }
                switch result {
                case .success:
                    allowed.insert(source)
                    if denied.remove(source) != nil { onAccessRestored?(source) }
                    request(nil, source: source, pid: pid)
                case .failure(let error):
                    recordDenial(error, for: source)
                }
            }
        }
    }

    private func forget(_ source: MusicSource) {
        pendingConsent[source] = nil
        expired.remove(source)
        followUp[source] = nil
        allowed.remove(source)
        watchdogs.removeValue(forKey: source)?.cancel()
        requests[source] = nil
        authorized.remove(source)
        tracks[source] = nil
        since[source] = nil
        qualifying.remove(source)
    }

    @objc private func notification(_ note: Notification) {
        guard let source = MusicSource.native.first(where: { $0.notification == note.name }),
              let fields = note.userInfo else { return }
        receive(source, fields: fields)
    }

    func receive(_ source: MusicSource, fields: [AnyHashable: Any]) {
        guard observing, !source.isBrowser, let state = fields["Player State"] as? String,
              ["Playing", "Paused", "Stopped"].contains(state) else { return }
        if running(source) != pids[source] { reconcile() }
        guard let pid = pids[source] else { return }
        if state != "Stopped", !authorized.contains(source), !denied.contains(source) {
            if allowed.contains(source) { request(nil, source: source, pid: pid) }
            else { checkPermission(source, pid: pid) }
        }
        revisions[source, default: 0] &+= 1
        if state == "Stopped" { update(nil, source: source); return }
        func text(_ key: String) -> String? {
            guard let value = fields[key] as? String else { return nil }
            let trimmed = value.prefix(256).split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let old = tracks[source]
        let name = text("Name")
        let title = name ?? old?.title ?? source.applicationName
        let artist = text("Artist") ?? (title == old?.title ? old?.artist : nil) ?? ""
        update(MusicTrack(source: source, title: title, artist: artist, isPlaying: state == "Playing",
                          canControl: authorized.contains(source)), source: source)
    }

    func control(_ command: MusicCommand) {
        guard observing, let track = current, track.canControl else { return }
        if track.source.isBrowser {
            guard command == .playPause, let route = track.browser, route == web, route.canControl else { return }
            browser?.perform(route)
            return
        }
        guard let pid = pids[track.source], pid == running(track.source) else { reconcile(); return }
        // Keep one more press while waiting for the previous action or
        // its state refresh. Never replay across a timeout or a PID change.
        if requests[track.source] != nil { followUp[track.source] = command }
        else { request(command, source: track.source, pid: pid) }
    }

    private func request(_ command: MusicCommand?, source: MusicSource, pid: pid_t) {
        guard observing, allowed.contains(source), !denied.contains(source),
              requests[source] == nil, running(source) == pid else { return }
        let token = UUID()
        let revision = revisions[source, default: 0]
        requests[source] = token
        watchdogs[source] = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, requests[source] == token else { return }
            requests[source] = nil
            watchdogs[source] = nil
            followUp[source] = nil
            authorized.remove(source)
            publish()
        }
        // The transport has its own deadline. The independent watchdog also
        // ignores late replies even if a player never honors its timeout.
        DispatchQueue.global(qos: .userInitiated).async { [weak self, send] in
            let result = Result { try send(command, source, pid) }
            DispatchQueue.main.async { [weak self] in
                guard let self, observing, requests[source] == token else { return }
                watchdogs.removeValue(forKey: source)?.cancel()
                requests[source] = nil
                guard running(source) == pid else { reconcile(); return }
                switch result {
                case .success(let track):
                    authorized.insert(source)
                    if revisions[source, default: 0] == revision {
                        if command != nil && track == nil {
                            request(nil, source: source, pid: pid)
                        } else {
                            update(track, source: source)
                        }
                    }
                case .failure(let error):
                    authorized.remove(source)
                    recordDenial(error, for: source)
                }
                publish()
                if requests[source] == nil, let next = followUp.removeValue(forKey: source),
                   current?.source == source, current?.canControl == true {
                    control(next)
                }
            }
        }
    }

    private func update(_ track: MusicTrack?, source: MusicSource) {
        // A short interruption never earned the card. A pause immediately
        // afterwards cannot turn it into the most recent paused winner.
        if track?.isPlaying == false, qualifying.contains(source), let start = since[source],
           start.duration(to: now()) < .seconds(1) {
            expired.insert(source)
            tracks[source] = nil
            since[source] = nil
            qualifying.remove(source)
            publish()
            return
        }
        // Metadata can refresh long after pausing. A repeat must not
        // restart the five-minute window or require retaining a title.
        if track?.isPlaying != false { expired.remove(source) }
        else if expired.contains(source) { return }
        if tracks[source]?.isPlaying != track?.isPlaying {
            since[source] = track == nil ? nil : now()
            qualifying.remove(source)
            // Discovery of a lone native player can render immediately.
            // Replacing a valid winner requires a full second of playback.
            if track?.isPlaying == true, let current, current.source != source {
                qualifying.insert(source)
            }
        }
        tracks[source] = track
        publish()
    }

    private func publish() {
        expiry?.cancel()
        expiry = nil
        let instant = now()
        var deadline: ContinuousClock.Instant?
        var winner: (track: MusicTrack, start: ContinuousClock.Instant)?
        func consider(_ track: MusicTrack, since start: ContinuousClock.Instant) {
            if let previous = winner {
                if previous.track.isPlaying != track.isPlaying {
                    if !track.isPlaying { return }
                } else if start < previous.start || (start == previous.start && current?.source != track.source) {
                    return
                }
            }
            winner = (track, start)
        }
        // Reserve the app even while its title is waiting to displace a
        // different player. Quiet passages do not release this reservation.
        var playing = Set<String>()
        for source in MusicSource.native {
            guard let track = tracks[source], let start = since[source] else { continue }
            if track.isPlaying { playing.insert(source.bundleID) }
            if !track.isPlaying {
                let end = start + .seconds(300)
                if instant >= end {
                    expired.insert(source)
                    tracks[source] = nil
                    since[source] = nil
                    continue
                }
                deadline = min(deadline ?? end, end)
            } else if qualifying.contains(source) {
                let ready = start + .seconds(1)
                if instant < ready {
                    deadline = min(deadline ?? ready, ready)
                    continue
                }
                qualifying.remove(source)
            }
            consider(track.controls(authorized.contains(source)), since: start)
        }
        // BrowserMedia owns the four-second freshness deadline, pause expiry,
        // and qualification across tabs. Its relative ages use the same clock.
        if let web {
            let age = web.since.duration(to: instant)
            if web.isPlaying ? age >= .seconds(1) : age >= .zero && age < .seconds(300) {
                let track = MusicTrack(browser: web)
                if track.isPlaying { playing.insert(track.source.bundleID) }
                consider(track, since: web.since)
            } else {
                self.web = nil
            }
        }
        if let deadline {
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: instant.duration(to: deadline)) } catch { return }
                self?.publish()
            }
        }
        currentStart = winner?.start
        let track = winner?.track
        if track != current || playing != playingApps {
            playingApps = playing
            current = track
            onChange?(track)
        }
    }
}
