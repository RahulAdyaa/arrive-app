import Foundation

struct SoundApp: Equatable, Sendable {
    let key: String
    let name: String
    let path: String
    let pid: pid_t

    var subtitle: String { key == "web" ? "Safari or a web app" : "Playing sound" }
    var symbol: String { key == "web" ? "globe" : "speaker.wave.2.fill" }
}

struct SoundClient: Equatable, Sendable {
    let app: SoundApp
    let object: UInt32
    let pid: pid_t
    let route: UInt64
}

struct SoundGroup: Equatable, Sendable {
    let app: SoundApp
    let clients: [SoundClient]
}

// Each discovery callback is a full snapshot. Preserve recency across
// unrelated notifications, and merge all of an app's helpers into one tap.
struct SoundSelection {
    private var order: [String] = []
    private(set) var groups: [SoundGroup] = []

    mutating func update(_ clients: [SoundClient]) {
        let grouped = Dictionary(grouping: clients, by: { $0.app.key })
        order.removeAll { grouped[$0] == nil }
        for client in clients where !order.contains(client.app.key) {
            order.insert(client.app.key, at: 0)
        }
        groups = order.prefix(4).compactMap { key in
            guard let entries = grouped[key]?.sorted(by: { $0.object < $1.object }),
                  let first = entries.first else { return nil }
            return SoundGroup(app: first.app, clients: entries)
        }
    }
}

/// Every decision represents a complete 100 ms of audio, regardless of the
/// UI frame rate. Gaps cannot earn time. Use monotonic time for expiration.
struct SoundGate {
    typealias Instant = ContinuousClock.Instant
    private struct Activity {
        var app: SoundApp
        var hits: [Instant] = []
        var began: Instant?
        var lastAudible: Instant
        var lastSignal: Instant
        var lastShown: Instant?

        var hideAt: Instant? {
            guard began != nil else { return nil }
            return min(lastAudible + .seconds(4), lastSignal + .milliseconds(1500))
        }

        mutating func expire(_ now: Instant) {
            hits.removeAll { $0 <= now - .seconds(3) }
            if let hideAt, now >= hideAt {
                began = nil
                // The short cutoff can leave old audible windows in the
                // three-second history. A return needs five fresh windows.
                hits.removeAll()
            }
        }
    }

    private var activity: [String: Activity] = [:]
    private var title: MusicTrack?
    private var titleStart: Instant?

    private var playingApps = Set<String>()
    private var released: [String: Instant] = [:]

    mutating func setTitle(_ next: MusicTrack?, since: Instant, playingApps: Set<String> = [],
                           at instant: Instant? = nil) {
        if next?.browser != nil || title?.source != next?.source || title?.isPlaying != next?.isPlaying {
            titleStart = since
        }
        title = next
        var reserved = playingApps
        if let next, next.isPlaying { reserved.insert(next.source.bundleID) }
        // Discard even the fast-return credit. A read delivered just after
        // pause, quit or tab close may still contain windows from the title.
        for key in reserved.subtracting(self.playingApps) { activity[key] = nil }
        for key in self.playingApps.subtracting(reserved) { released[key] = instant ?? since }
        self.playingApps = reserved
    }

    mutating func receive(_ app: SoundApp, audible: Bool, at now: Instant) {
        guard audible, !playingApps.contains(app.key) else { return }
        if let end = released[app.key], now < end + .milliseconds(100) { return }
        var state = activity[app.key] ?? Activity(app: app, lastAudible: now, lastSignal: now)
        state.expire(now)
        state.app = app
        state.lastAudible = now
        state.lastSignal = max(state.lastSignal, now)
        state.hits.append(now)
        let returning = state.lastShown.map { now <= $0 + .seconds(30) } ?? false
        let required = returning ? 5 : 20
        if state.began == nil, state.hits.count >= required {
            state.began = state.hits[state.hits.count - required]
        }
        if state.began != nil { state.lastShown = now }
        activity[app.key] = state
    }

    // A quiet nonzero sample can keep an existing card through a speech
    // pause, even between completed windows. It cannot qualify or revive one.
    mutating func signal(_ app: SoundApp, at now: Instant) {
        guard let end = activity[app.key]?.hideAt, now < end else { return }
        activity[app.key]?.lastSignal = now
    }

    mutating func winner(at now: Instant) -> SoundApp? {
        var newest = title?.isPlaying == true ? titleStart : nil
        var app: SoundApp?
        for (key, var state) in activity {
            state.expire(now)
            if state.began == nil, state.hits.isEmpty,
               state.lastShown.map({ now > $0 + .seconds(30) }) ?? true {
                activity[key] = nil
                continue
            }
            activity[key] = state
            guard let start = state.began else { continue }
            if let newest, start <= newest { continue }
            newest = start
            app = state.app
        }
        return app
    }

    // One-shot deadlines keep the last card from sticking when a device
    // stops delivering entirely. They never start a tap or rediscover apps.
    var deadline: Instant? {
        activity.values.compactMap { state -> Instant? in
            if let hideAt = state.hideAt { return hideAt }
            let keepHits = state.lastAudible + .seconds(3)
            return max(keepHits, state.lastShown.map { $0 + .seconds(30) + .milliseconds(1) } ?? keepHits)
        }.min()
    }
}

struct SoundReading: Sendable {
    let group: SoundGroup
    let windows: UInt32
    let levels: [Float]?
    var access: AudioCaptureAccess?
    var finished = false
    var waiting = false
}

@MainActor protocol SoundInput: AnyObject {
    func observe(_ changed: @escaping @MainActor ([SoundClient]) -> Void)
    func replace(_ groups: [SoundGroup])
    func readings() async -> [SoundReading]
    func close()
}

/// Visual ownership is a subscription only. Hover, full screen and energy
/// saving can detach the bars without pausing the audibility check.
@MainActor final class SoundMonitor: WaveSampling {
    private let input: SoundInput
    private let now: () -> SoundGate.Instant
    private var gate = SoundGate()
    private var selection = SoundSelection()
    private var loop: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var scheduled: SoundGate.Instant?
    private var epoch = 0
    private var version = 0
    private var visual: (key: String, send: @MainActor ([Float]?) -> Void)?
    private(set) var active = false
    var hasOutputs: Bool { !selection.groups.isEmpty }
    private(set) var current: SoundApp?
    var changed: ((SoundApp?) -> Void)?
    var outputsChanged: (() -> Void)?
    // Track actual signal by output, independently of app-wide access.
    // Hold the playing title across client loss while the wings are covered.
    private var heard = [String: pid_t]()
    private var titleKey: String?
    private var reported: AudioCaptureAccess?
    var accessChanged: ((AudioCaptureAccess) -> Void)?

    init(input: SoundInput, now: @escaping () -> SoundGate.Instant = { .now }) {
        self.input = input
        self.now = now
    }

    func enable() {
        guard !active else { return }
        active = true
        input.observe { [weak self, epoch] clients in
            guard let self, self.active, self.epoch == epoch else { return }
            let previous = self.selection.groups
            self.selection.update(clients)
            let next = self.selection.groups
            guard previous != next else { return }
            self.version += 1
            self.pruneSignalHistory()
            self.input.replace(next)
            self.loop?.cancel()
            self.loop = nil
            // The old tap closes even when just a helper or route changes.
            // Its replacement may never return a frame.
            if let visual = self.visual, let old = previous.first(where: { $0.app.key == visual.key }),
               !next.contains(old) {
                visual.send(nil)
            }
            self.publish()
            // A helper can join or leave without changing the winning app.
            self.outputsChanged?()
            if next.isEmpty { self.report(.noEvidence) }
            else { self.measure() }
        }
    }

    // One explicit retry preserves discovery, title ownership, timing and
    // the visual subscription. The serial worker closes before reopening.
    func retry() {
        guard active, !selection.groups.isEmpty else { return }
        version += 1
        loop?.cancel()
        reported = nil
        visual?.send(nil)
        input.replace([])
        input.replace(selection.groups)
        measure()
    }

    func disable() {
        guard active else { return }
        active = false
        epoch += 1
        version += 1
        loop?.cancel()
        loop = nil
        expiry?.cancel()
        expiry = nil
        scheduled = nil
        input.close()
        visual = nil
        selection = SoundSelection()
        heard.removeAll()
        titleKey = nil
        gate = SoundGate()
        current = nil
        reported = nil
    }

    func title(_ track: MusicTrack?, since: SoundGate.Instant, playingApps: Set<String>) {
        titleKey = track?.source.bundleID
        pruneSignalHistory()
        gate.setTitle(track, since: since, playingApps: playingApps, at: now())
        publish()
    }

    private func measure() {
        loop = Task { [weak self, input, version] in
            while !Task.isCancelled {
                let readings = await input.readings()
                guard let self, !Task.isCancelled, self.version == version else { return }
                self.accept(readings)
                if readings.allSatisfy(\.finished) {
                    self.loop = nil
                    return
                }
                do { try await Task.sleep(for: .milliseconds(self.visual == nil ? 100 : 34)) }
                catch { return }
            }
        }
    }

    func accept(_ readings: [SoundReading]) {
        guard active else { return }
        let time = now()
        var access: AudioCaptureAccess?
        for sample in readings where selection.groups.contains(sample.group) {
            // A usable stream beats a failing or silent peer in either order.
            switch sample.access {
            case .receiving: access = .receiving
            case .denied where access != .receiving: access = .denied
            case .unverified where access == nil: access = .unverified
            default: break
            }
            let app = sample.group.app
            let count = 31 - sample.windows.leadingZeroBitCount
            if count > 0 {
                for index in (0..<count).reversed() {
                    gate.receive(app, audible: (sample.windows >> index) & 1 != 0,
                                 at: time - .milliseconds(100 * index))
                }
            }
            if sample.access == .receiving {
                heard[app.key] = app.pid
                gate.signal(app, at: time)
            }
            if let visual, visual.key == app.key, !sample.waiting { visual.send(sample.levels) }
        }
        report(access ?? .noEvidence)
        publish()
    }

    private func report(_ access: AudioCaptureAccess) {
        guard reported != access else { return }
        reported = access
        accessChanged?(access)
    }

    private func publish() {
        let time = now()
        let next = gate.winner(at: time)
        if next != current {
            current = next
            changed?(next)
        }
        // A continuing sound keeps moving its deadline forward. Recheck
        // once at the earlier deadline instead of rescheduling every frame.
        let end = gate.deadline
        if let end, let scheduled, scheduled <= end { return }
        expiry?.cancel()
        expiry = nil
        scheduled = end
        if let end, end > time {
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: time.duration(to: end)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.scheduled = nil
                self.publish()
            }
        }
    }

    private func pruneSignalHistory() {
        heard = heard.filter { key, pid in
            key == titleKey || selection.groups.contains { $0.app.key == key && $0.app.pid == pid }
        }
    }

    // WebKit clients are collapsed into a single "web" group. Never
    // attribute another web app's audio to a page on ambiguous evidence.
    func matchesOutput(_ app: SoundApp, pid: pid_t, paused: Bool = false) -> Bool {
        let group = selection.groups.first { $0.app.key == app.key }
        if app.key == "web" {
            guard let group else { return paused }
            return group.clients.allSatisfy { $0.pid == pid }
        }
        guard let group else { return paused || app.pid == pid }
        return group.app == app && (app.pid == pid || group.clients.contains { $0.pid == pid })
    }

    func hasSignal(for player: WavePlayer) -> Bool {
        heard[player.sound?.key ?? player.source.bundleID] == player.pid
    }

    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {
        visual = (player.sound?.key ?? player.source.bundleID, deliver)
    }
    func stop() { visual = nil }
    func reset() { stop() }

    deinit { loop?.cancel(); expiry?.cancel() }
}
