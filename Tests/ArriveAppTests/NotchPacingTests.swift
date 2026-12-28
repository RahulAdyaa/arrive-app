#if DEBUG
import AppKit
import ArriveIPC
import HubCore
import QuartzCore
import Testing
@testable import Arrive

/// Keep work on the display callback to a minimum. CSV formatting, statistics
/// and assertions happen after the display link has been invalidated.
@MainActor private final class PacingProbe: NSObject {
    struct Sample {
        let phase: Int
        let elapsed: Double
        let callback: Double
        let display: Double
        let target: Double
        let duration: Double
        let progress: CGFloat
        var active: Bool { progress > 0.02 && progress < 0.98 }
    }

    private let host: NotchHostingView
    private var phase = 0
    private var start = CACurrentMediaTime()
    private(set) var samples: [Sample] = []

    init(host: NotchHostingView) {
        self.host = host
        super.init()
        samples.reserveCapacity(7000)
    }

    func beginPhase() {
        phase += 1
        start = CACurrentMediaTime()
    }

    @objc func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        // Keep one warm-up sample as the baseline for the first real interval.
        if phase == 0 { samples.removeAll(keepingCapacity: true) }
        samples.append(Sample(phase: phase, elapsed: now - start, callback: now,
                              display: link.timestamp, target: link.targetTimestamp,
                              duration: link.duration, progress: host.presentedProgress))
    }
}

/// Synthetic input keeps the display test independent of player permissions.
@MainActor private final class PacingWave: WaveSampling {
    var loop: Task<Void, Never>?
    var starts = 0
    var stops = 0
    var updates = 0

    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {
        starts += 1
        loop = Task { [weak self] in
            var phase = 0
            while !Task.isCancelled {
                self?.updates += 1
                deliver((0..<5).map { abs(sin(Float(phase + $0) * 0.8)) })
                phase += 1
                do { try await Task.sleep(for: .milliseconds(34)) } catch { return }
            }
        }
    }

    func stop() {
        stops += 1
        loop?.cancel()
        loop = nil
    }

    func reset() {}
}

/// Reports one made-up song with its time and cover, as macOS would.
@MainActor private final class PacingPlayer: NowPlayingProviding {
    var onChange: ((NowPlayingItem?) -> Void)?
    var song: NowPlayingItem?
    func start() { onChange?(song) }
    func stop() {}
    func perform(_ command: MusicCommand, on item: NowPlayingItem) {}
    func cover(_ reply: @escaping (NowPlayingPicture) -> Void) {
        if let song, let cover = SongCover(data: MadeUpCover.sunset) { reply((song, cover)) }
    }
}

/// Run alone with ARRIVE_TEST_PACING set to an output directory. A display
/// link reports refresh timing and main-thread delivery, not GPU presentation.
/// ARRIVE_TEST_STRETCH=1 exercises the event wings with the same timing limits.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_PACING"] != nil))
@MainActor func measureNotchPacing() async throws {
    _ = NSApplication.shared
    let path = try #require(ProcessInfo.processInfo.environment["ARRIVE_TEST_PACING"])
    let stretch = ProcessInfo.processInfo.environment["ARRIVE_TEST_STRETCH"] == "1"
    let folder = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let screen = try #require(NSScreen.screens.first { candidate in
        guard let id = candidate.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return false }
        return CGDisplayIsBuiltin(id.uint32Value) != 0 && NotchPlacement(screen: candidate) != nil
    }, "This check needs the built-in notched display.")
    let hz = screen.maximumFramesPerSecond
    try #require(hz > 0)
    let suite = "ArrivePacing-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let wave = ProcessInfo.processInfo.environment["ARRIVE_PACING_WAVE"] == "1"
    // "only": no job, so the hover is the full music view.
    let only = ProcessInfo.processInfo.environment["ARRIVE_PACING_MUSIC"] == "only"
    let music = wave || only || ProcessInfo.processInfo.environment["ARRIVE_PACING_MUSIC"] == "1"
    let player = MusicMonitor(running: { $0 == .spotify ? 404 : nil }, send: { _, _, _ in
        // Longer than the entire measurement. Never involve a real player.
        Thread.sleep(forTimeInterval: 45)
        return nil
    })
    let reports = PacingPlayer()
    if only { for key in ["hasLaunched", "showAnySound", "showNowPlaying"] { defaults.set(true, forKey: key) } }
    let model = HubModel(defaults: defaults, musicMonitor: player, soundMonitor: SoundMonitor(input: PermissionInput()),
                         nowPlaying: reports, clock: { 0 })
    if music {
        model.toggleMusic()
        player.receive(.spotify, fields: ["Player State": "Playing", "Name": "Northbound", "Artist": "Elm Court"])
        try #require(model.song?.source == .spotify)
        print("Pacing with music and an unresponsive player")
    }
    let home = URL(fileURLWithPath: "/private/tmp/" + suite)
    defer { try? FileManager.default.removeItem(at: home) }
    if only {
        let raw: [String: Any] = ["bundleIdentifier": "com.spotify.client", "processIdentifier": 404, "playing": true,
                                  "title": "Northbound", "artist": "Elm Court", "durationMicros": 600e6,
                                  "elapsedTimeMicros": 5e6, "timestampEpochMicros": Date.now.timeIntervalSince1970 * 1e6]
        reports.song = try NowPlayingDecoder.snapshot(JSONSerialization.data(withJSONObject: raw))
        model.paths = try HubPaths(directory: home)
        model.setSoundDisplay(available: true)
        for _ in 0..<300 where model.cover == nil { try await Task.sleep(for: .milliseconds(10)) }
        let shown = NotchPeek(model: model)
        try #require(shown.layout.musicOnly && shown.player?.cover != nil && shown.player?.time != nil)
        print("Pacing the full music view with a cover and a running time")
    }
    let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
    let sampler = PacingWave()
    let notch = NotchPanelPresenter(model: model, reduceMotion: { false }, trackMouse: false,
        wave: wave ? MusicWave(surface: WaveWings(), sampler: sampler) : nil,
        look: { ProcessInfo.processInfo.environment["ARRIVE_PACING_GLASS"] == "0" ? nil : .system })
    if wave {
        notch.playerPID = { _ in 404 }
        notch.lowPower = { false }
        model.toggleMusicWave()
        print("Pacing with the wave driven by synthetic band levels")
    }
    defer {
        notch.refresh(summary: Summary(model), visible: false, screens: [])
        model.stop()
        defaults.removePersistentDomain(forName: suite)
    }
    for title in (only ? [] : music ? ["make"] : ["make", "download.zip"]) {
        let now = Date()
        try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                  title: title, state: .running, startedAt: now, updatedAt: now))
    }
    if ProcessInfo.processInfo.environment["ARRIVE_PACING_TIMER"] == "1" {
        try model.installClocks(ClockEngine(paths: nil), play: {})
        try model.startTimer(seconds: 600)
        print("Pacing with live timer")
    }
    notch.refresh(summary: Summary(model), visible: true, screens: [screen])
    let window = try #require(NSApp.windows.first {
        !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
    } as? FloatingPanel)
    let host = try #require(window.contentView as? NotchHostingView)
    let camera = try #require(host.rootView.content.placement).frame
    let probe = PacingProbe(host: host)
    let ready = NotchEvent(kind: .ready, title: "Both ready", subtitle: "make · download.zip", segments: [true, true])
    let cycles = 20
    // The pointer rests first, as in real use. The glass is built then.
    let dwell = ProcessInfo.processInfo.environment["ARRIVE_PACING_DWELL"] == "1"
    var incorrectPhases = [Int]()
    let initialFrame = window.frame
    let initialCalls = window.setFrameCount
    let draws: Int, layouts: Int
    var motionCount = 0
    var idleStart: Int?
    do {
        let link = screen.displayLink(target: probe, selector: #selector(PacingProbe.tick(_:)))
        let rate = Float(hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        try await Task.sleep(for: .milliseconds(450))
        try #require(!probe.samples.isEmpty, "No display-link callback before the first cycle.")
        let initialDraws = host.drawCount, initialLayouts = host.layoutCount
        for phase in 1...(2 * cycles) {
            let opening = !phase.isMultiple(of: 2)
            probe.beginPhase()
            let phaseMatches: Bool
            if stretch {
                // Include the real display warmup, reveal and fade. Only the
                // idle hold is shortened to keep 20 cycles practical.
                if opening { notch.enqueue(ready) }
                else { notch.finishPreviewEvent() }
                try await Task.sleep(for: .milliseconds(opening ? 850 : 750))
                let event: NotchEvent? = opening ? ready : nil
                let shape = host.presentedPath?.boundingBoxOfPath ?? .zero
                let targetWidth = camera.width + (opening ? 112 : 0)
                let targetHeight = camera.height + (opening ? 52 : 0)
                phaseMatches = notch.currentEvent == event &&
                    abs(shape.width - targetWidth) < 0.02 && abs(shape.height - targetHeight) < 0.02 &&
                    abs(shape.midX + window.frame.minX - camera.midX) < 0.01
            } else {
                if dwell { notch.setPreviewPointer(inside: opening) } else { notch.setPreviewOpen(opening) }
                // At 600 ms the 560 ms closing spring has ended but the
                // 120 ms cleanup delay still owns the notch. For the wave
                // case also sample the return and several live band updates.
                let before = sampler.updates
                let rest = wave ? 1_050 : dwell ? 1_000 : 600
                try await Task.sleep(for: .milliseconds(opening ? (dwell ? 850 : 700) : rest))
                phaseMatches = host.rootView.content.isOpen == opening &&
                    (!wave || (opening ? sampler.loop == nil : sampler.updates >= before + 3))
            }
            let progress = host.presentedProgress
            if !window.isVisible || window.ignoresMouseEvents == opening ||
                !phaseMatches || abs(progress - (opening ? 1 : 0)) > 0.02 {
                incorrectPhases.append(phase)
            }
        }
        if wave {
            #expect(sampler.stops == cycles)
            #expect(sampler.starts == cycles + 1)
            print("Wave starts", sampler.starts, "stops", sampler.stops)
        }
        motionCount = probe.samples.count
        draws = host.drawCount - initialDraws
        layouts = host.layoutCount - initialLayouts
        // Optional control using the same link, screen and two jobs. Keep
        // its intervals strictly separate from the 20-cycle requirement.
        if ProcessInfo.processInfo.environment["ARRIVE_PACING_CONTROL"] == "1" {
            try await Task.sleep(for: .milliseconds(500))
            idleStart = probe.samples.count - 1
            probe.beginPhase()
            try await Task.sleep(for: .seconds(stretch ? 32 : 26))
        }
    }
    let calls = window.setFrameCount - initialCalls
    let threshold = 1.5 / Double(hz)
    var displayGaps = [Double](), callbackGaps = [Double]()
    var transitions = Set<Int>()
    var csv = "cycle,phase,phase_s,progress,display_s,callback_s,target_s,link_duration_ms,target_interval_ms,display_interval_ms,callback_interval_ms,requested_hz,limit_ms,display_over_limit,callback_over_limit\n"
    // Progress samples estimate the presentation layer at callback time.
    // Trim the spring tails and never count a pause between two phases.
    var activePairs = 0, repeats = 0, streak = 0, longestStreak = 0, late = 0
    var lastChange: Double?, longestGap = 0.0
    let motion = probe.samples.prefix(motionCount)
    for (previous, sample) in zip(motion, motion.dropFirst()) {
        let display = sample.display - previous.display
        let callback = sample.callback - previous.callback
        displayGaps.append(display)
        callbackGaps.append(callback)
        if sample.callback > sample.target { late += 1 }
        if sample.active { transitions.insert(sample.phase) }
        if sample.phase == previous.phase && previous.active && sample.active {
            activePairs += 1
            if sample.progress == previous.progress {
                repeats += 1
                streak += 1
                longestStreak = max(longestStreak, streak)
            } else {
                longestGap = max(longestGap, sample.callback - (lastChange ?? previous.callback))
                lastChange = sample.callback
                streak = 0
            }
        } else {
            lastChange = sample.active ? sample.callback : nil
            streak = 0
        }
        let label = sample.phase.isMultiple(of: 2) ? "close" : "open"
        csv += "\((sample.phase + 1) / 2),\(label),\(sample.elapsed),\(sample.progress),"
        csv += "\(sample.display),\(sample.callback),\(sample.target),\(sample.duration * 1000),"
        csv += "\((sample.target - sample.display) * 1000),\(display * 1000),\(callback * 1000),"
        csv += "\(hz),\(threshold * 1000),\(display > threshold),\(callback > threshold)\n"
    }
    var output = folder.appendingPathComponent("notch-pacing.csv")
    if FileManager.default.fileExists(atPath: output.path) {
        output = folder.appendingPathComponent("notch-pacing-\(UUID().uuidString).csv")
    }
    try Data(csv.utf8).write(to: output, options: .withoutOverwriting)
    let longDisplays = displayGaps.filter { $0 > threshold }.count
    let longCallbacks = callbackGaps.filter { $0 > threshold }.count
    let count = displayGaps.count
    try #require(count > 0)
    let observedHz = Double(count) / displayGaps.reduce(0, +)
    print("Motion", stretch ? "stretch" : "hover")
    print("Built-in display max and requested Hz", hz, "observed link Hz", observedHz,
          "limit ms", threshold * 1000, "cycles", cycles, "intervals", count, "setFrame calls", calls)
    print("Display intervals over limit", longDisplays, "max ms", (displayGaps.max() ?? 0) * 1000)
    print("Callback intervals over limit", longCallbacks, "max ms", (callbackGaps.max() ?? 0) * 1000)
    print("Callbacks past target", late, "host draws", draws, "layouts", layouts)
    print("Active pairs", activePairs, "repeats", repeats, "longest repeat streak", longestStreak,
          "max ms between observed changes", longestGap * 1000)
    print("Pacing CSV", output.path)
    if let idleStart {
        let control = probe.samples.dropFirst(idleStart)
        try #require(control.count > 1)
        var log = "elapsed_s,progress,display_interval_ms,callback_interval_ms,display_over_limit\n"
        var intervals = [Double]()
        for (a, b) in zip(control, control.dropFirst()) {
            let gap = b.display - a.display
            intervals.append(gap)
            log += "\(b.elapsed),\(b.progress),\(gap * 1000),\((b.callback - a.callback) * 1000),\(gap > threshold)\n"
        }
        let url = output.deletingPathExtension().appendingPathExtension("control.csv")
        try Data(log.utf8).write(to: url, options: .withoutOverwriting)
        #expect(control.allSatisfy { abs($0.progress) < 0.001 })
        print("Resting control intervals", intervals.count, "over limit", intervals.filter { $0 > threshold }.count,
              "max ms", (intervals.max() ?? 0) * 1000)
    }
    #expect(hz >= 120, "A lower refresh mode does not verify the 120 Hz target.")
    #expect(calls == 0)
    #expect(window.frame == initialFrame)
    #expect(incorrectPhases.isEmpty)
    #expect(transitions.count == 2 * cycles)
    #expect(longestStreak < 3, "The active presentation stayed fixed for three consecutive refresh intervals.")
    #expect(longDisplays == 0, "Display-link intervals exceeded 1.5× the requested refresh interval.")
}

@MainActor private final class DropProbe: NSObject {
    let view: ShelfDropView
    var phase = 0
    var samples: [(phase: Int, display: Double, callback: Double, progress: CGFloat)] = []
    init(view: ShelfDropView) { self.view = view; super.init(); samples.reserveCapacity(7000) }
    @objc func tick(_ link: CADisplayLink) {
        samples.append((phase, link.timestamp, CACurrentMediaTime(), view.drawnProgress))
    }
}

/// The drop area with the same limits as the hover list. Set
/// ARRIVE_TEST_DROP_PACING to run it alone, on the built-in display.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_DROP_PACING"] != nil))
@MainActor func measureDropPacing() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first { NotchPlacement(screen: $0) != nil })
    let place = try #require(NotchPlacement(screen: screen)).dropArea
    let hz = screen.maximumFramesPerSecond, limit = 1.5 / Double(hz), cycles = 20
    let view = ShelfDropView(shelf: FileShelf()), panel = FloatingPanel(shadow: false)
    panel.activeLook = true
    panel.contentView = view
    panel.ignoresMouseEvents = true
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    panel.setFrame(place.windowFrame, display: false)
    defer { panel.orderOut(nil); panel.contentView = nil }
    let probe = DropProbe(view: view)
    // As in real use, where the file still has a way to go.
    view.prepare(place, look: .system)
    let link = screen.displayLink(target: probe, selector: #selector(DropProbe.tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(hz), maximum: Float(hz), preferred: Float(hz))
    link.add(to: .main, forMode: .common)
    defer { link.invalidate() }
    try await Task.sleep(for: .milliseconds(450))
    probe.samples.removeAll(keepingCapacity: true)
    var wrong = [Int]()
    for cycle in 1...cycles {
        probe.phase = 2 * cycle - 1
        view.open(place, look: .system, reduceMotion: false)
        panel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(750))
        if abs(view.drawnProgress - 1) > 0.02 { wrong.append(probe.phase) }
        probe.phase = 2 * cycle
        view.close(animated: true) { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(650))
        if panel.isVisible { wrong.append(probe.phase) }
    }
    link.invalidate()
    var long = 0, slow = 0, worst = 0.0, worstCallback = 0.0, streak = 0, longest = 0, moved = Set<Int>()
    for (a, b) in zip(probe.samples, probe.samples.dropFirst()) {
        let gap = b.display - a.display, callback = b.callback - a.callback
        worst = max(worst, gap); worstCallback = max(worstCallback, callback)
        if gap > limit { long += 1 }
        if callback > limit { slow += 1 }
        let active = a.phase == b.phase && (0.02..<0.98).contains(a.progress) && (0.02..<0.98).contains(b.progress)
        if active { moved.insert(b.phase) }
        streak = active && a.progress == b.progress ? streak + 1 : 0
        longest = max(longest, streak)
    }
    print("Drop pacing: \(hz) Hz, \(probe.samples.count) samples, \(cycles) cycles, limit \(limit * 1000) ms")
    print("Drop display intervals over limit \(long), longest \(worst * 1000) ms; callbacks over limit \(slow), longest \(worstCallback * 1000) ms; longest standstill \(longest) frames")
    #expect(wrong.isEmpty && moved.count == 2 * cycles)
    #expect(longest < 3)
    #expect(long == 0)
}
#endif
