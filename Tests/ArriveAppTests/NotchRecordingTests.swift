#if DEBUG
import AppKit
import AVFoundation
import CoreImage
import HubCore
import ScreenCaptureKit
import Testing
import WaveCPUDSP
@testable import Arrive

/// Opt in with ARRIVE_TEST_RECORDINGS=/absolute/path and run this test alone.
/// A dedicated presenter receives synthetic jobs. Only its own pixels are
/// captured. Set ARRIVE_TEST_STRETCH=1 for a burst of queued events.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_RECORDINGS"] != nil))
@MainActor func recordNotchTransitions() async throws {
    _ = NSApplication.shared
    let path = try #require(ProcessInfo.processInfo.environment["ARRIVE_TEST_RECORDINGS"])
    try #require(path.hasPrefix("/"))
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let screen = try #require(NSScreen.screens.first { NotchPlacement(screen: $0) != nil })
    let stretch = ProcessInfo.processInfo.environment["ARRIVE_TEST_STRETCH"] == "1"
    let prefix = stretch ? "stretch" : "notch"
    for (speed, name) in [(1.0, "normal"), (0.25, "quarter-speed")] {
        let url = directory.appendingPathComponent("\(prefix)-\(name).mp4")
        try #require(!FileManager.default.fileExists(atPath: url.path), "Choose an empty recording folder")
        let suite = "NotchRecording-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        // Keep synthetic jobs live through the quarter-speed event holds.
        let model = HubModel(defaults: defaults, clock: { stretch ? 0 : HubModel.uptime })
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        let presenter = NotchPanelPresenter(model: model, reduceMotion: { false }, speed: speed, trackMouse: false)
        presenter.menuHidden = { _ in false } // Record the visible-menu case in any Space.
        defer {
            presenter.refresh(summary: Summary(model), visible: false, screens: [])
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        let now = Date()
        for (title, progress) in [("xcodebuild", Optional(0.62)), ("ffmpeg", nil)] {
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                title: title, state: .running, progress: progress,
                startedAt: now.addingTimeInterval(-15), updatedAt: now))
        }
        presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
        let window = try #require(NSApp.windows.first {
            !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
        })
        let host = try #require(window.contentView as? NotchHostingView)
        let original = window.frame
        let movie = try NotchMovie(host: host, url: url, stripHeight: stretch ? screen.safeAreaInsets.top + 52 + 24 : nil)
        if !stretch, speed == 1, ProcessInfo.processInfo.environment["ARRIVE_TEST_COMPOSITOR"] == "1" {
            if #available(macOS 14.4, *) {
                try await movie.verifyCompositor(window, presenter: presenter, directory: directory)
            } else {
                Issue.record("The compositor check needs macOS 14.4 or newer.")
            }
        }
        try await movie.record(window) {
            try await Task.sleep(for: .milliseconds(450))
            if stretch {
                try await recordEventBurst(presenter, host: host, window: window, speed: speed)
                #expect(window.frame == original)
                return
            }
            presenter.setPreviewOpen(true)
            try await Task.sleep(for: .seconds(0.8 / speed + 0.65))
            #expect(host.presentedProgress > 0.98)
            presenter.setPreviewOpen(false)
            try await Task.sleep(for: .seconds(0.6 / speed + 0.35))
            // Catch a genuine in-flight sample, including on variable-refresh
            // displays. Do not infer position from the nominal spring duration.
            host.onPointer?(CGPoint(x: original.midX, y: original.maxY - 8))
            let deadline = ContinuousClock.now.advanced(by: .seconds(1 / speed))
            while host.presentedProgress < 0.47 && .now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            let reversal = host.presentedProgress
            host.onPointer?(CGPoint(x: original.minX - 20, y: original.midY))
            #expect(!host.rootView.content.isOpen)
            print("Notch recording", name, "reversal at", reversal)
            #expect((0.4...0.7).contains(reversal))
            try await Task.sleep(for: .seconds(0.6 / speed + 0.35))
            #expect(host.presentedProgress < 0.02)
            #expect(window.frame == original)
        }
    }
}

/// Supply a generated beat mix only while the actual presenter owns the tap.
/// Each restart gets fresh filter and peak history, just like a new process tap.
@MainActor private final class MovieWave: WaveSampling {
    private(set) var deliver: (@MainActor ([Float]?) -> Void)?

    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {
        WaveCPUReset()
        self.deliver = deliver
    }

    func stop() { deliver = nil }
    func reset() { stop() }

    func play(_ gain: Float, frames: Int) async throws -> Float {
        var total: Float = 0
        for _ in 0..<frames {
            let send = try #require(deliver)
            var sample = [Float](repeating: 0, count: 5)
            WaveCPUSample(gain, &sample)
            send(gain == 0 ? nil : sample)
            total += sample.reduce(0, +)
            try await Task.sleep(for: .milliseconds(34))
        }
        return total / Float(5 * frames)
    }
}

/// The recorder includes exactly the two test panels. Only the music signal,
/// metadata and pointer positions are simulated. No real player is contacted.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_WAVE_MOVIE"] != nil))
@MainActor func recordMusicWave() async throws {
    _ = NSApplication.shared
    let path = try #require(ProcessInfo.processInfo.environment["ARRIVE_WAVE_MOVIE"])
    try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
    let screen = try #require(NSScreen.screens.first { NotchPlacement(screen: $0) != nil })
    let camera = try #require(NotchPlacement(screen: screen)).frame
    let suite = "WaveRecording-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "showMusic")
    defaults.set(true, forKey: "showMusicWave")
    let model = HubModel(defaults: defaults)
    let sampler = MovieWave()
    let wings = WaveWings()
    let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
    let presenter = NotchPanelPresenter(model: model, reduceMotion: { false }, trackMouse: false,
        wave: MusicWave(surface: wings, sampler: sampler))
    presenter.playerPID = { _ in 404 }
    presenter.menuHidden = { _ in false }
    presenter.lowPower = { false }
    defer {
        presenter.refresh(summary: Summary(model), visible: false, screens: [])
        wings.hide(animated: false)
        model.stop()
        defaults.removePersistentDomain(forName: suite)
    }
    func playback(_ playing: Bool) {
        model.setSong(MusicTrack(source: .spotify, title: "Northbound", artist: "Elm Court",
                                 isPlaying: playing, canControl: true))
        presenter.refresh(summary: Summary(model), visible: true, screens: [screen])
    }
    playback(true)
    await wings.waitForIcon()
    let window = try #require(NSApp.windows.first {
        !prior.contains(ObjectIdentifier($0)) && $0.contentView is NotchHostingView
    })
    let host = try #require(window.contentView as? NotchHostingView)
    try #require(wings.panel.isVisible && window.level.rawValue > wings.panel.level.rawValue)
    let movie = try NotchMovie(host: host, url: URL(fileURLWithPath: path), stripHeight: camera.height + 112)
    try await movie.record(window, underlay: wings.panel) {
        let loud = try await sampler.play(1, frames: 72)
        host.onPointer?(CGPoint(x: camera.midX, y: camera.midY))
        let deadline = ContinuousClock.now + .seconds(1)
        var overlap = false
        while .now < deadline {
            if sampler.deliver == nil, wings.panel.isVisible, host.presentedProgress > 0,
               let width = wings.body.presentation()?.bounds.width,
               width > camera.width && width < camera.width + 68 {
                overlap = true
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(overlap, "The wings should be collapsing behind the opening hover")
        #expect(host.presentedProgress > 0.98 && sampler.deliver == nil)
        try await Task.sleep(for: .milliseconds(500))
        host.onPointer?(nil)
        let resume = ContinuousClock.now + .seconds(2)
        while sampler.deliver == nil && .now < resume {
            try await Task.sleep(for: .milliseconds(8))
        }
        try #require(wings.panel.isVisible && sampler.deliver != nil)
        let quiet = try await sampler.play(0.0355, frames: 72)
        #expect(loud > quiet && quiet > 0)
        _ = try await sampler.play(0, frames: 24)
        #expect(wings.bars.allSatisfy { $0.bounds.height == 2.5 })
        playback(false)
        #expect(sampler.deliver == nil && wings.bars.allSatisfy { $0.bounds.height == 2.5 })
        try await Task.sleep(for: .milliseconds(3500))
        #expect(!wings.panel.isVisible)
    }
}

/// Only this fixture's wing panel is recorded. Simulate the measured Chrome
/// stop with fresh, exact-zero buffers while its output client remains open.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_WAVE_STOP_MOVIE"] != nil))
@MainActor func recordWaveStop() async throws {
    _ = NSApplication.shared
    let path = try #require(ProcessInfo.processInfo.environment["ARRIVE_WAVE_STOP_MOVIE"])
    try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
    let placement = try #require(NSScreen.screens.compactMap { NotchPlacement(screen: $0) }.first)
    let app = SoundApp(key: "com.google.Chrome", name: "Google Chrome",
                       path: "/Applications/Google Chrome.app", pid: 404)
    let group = SoundGroup(app: app, clients: [SoundClient(app: app, object: 1, pid: 404, route: 1)])
    let input = PermissionInput()
    let monitor = SoundMonitor(input: input)
    let wings = WaveWings()
    let wave = MusicWave(surface: wings, sampler: MovieWave())
    monitor.changed = { [weak monitor] source in
        let player = source.map { WavePlayer(source: .other, pid: $0.pid, sound: $0) }
        wave.update(player: player, playing: player != nil, placement: placement, covered: false,
                    reduceMotion: false, lowPower: false, shared: monitor)
    }
    defer {
        monitor.changed = nil
        wave.disable()
        monitor.disable()
        wings.hide(animated: false)
    }
    monitor.enable()
    input.snapshot?(group.clients)
    WaveCPUReset()
    var levels = [Float](repeating: 0, count: 5)
    WaveCPUSample(1, &levels)
    // Qualify the source with twenty audible 100 ms windows before capture.
    monitor.accept([SoundReading(group: group, windows: (1 << 21) - 1, levels: levels, access: .receiving)])
    await wings.waitForIcon()
    try #require(monitor.current == app && wings.panel.isVisible)
    let host = try #require(wings.panel.contentView)
    let movie = try NotchMovie(host: host, url: URL(fileURLWithPath: path), stripHeight: nil)
    try await movie.record(wings.panel) {
        for frame in 0..<60 {
            try await Task.sleep(for: .milliseconds(34))
            WaveCPUSample(1, &levels)
            monitor.accept([SoundReading(group: group, windows: frame % 3 == 2 ? 3 : 1,
                                         levels: levels, access: .receiving)])
        }
        try #require(wings.bars.contains { $0.bounds.height > 4 })
        let stopped = ContinuousClock.now
        var dots, cardGone, hidden: Duration?
        var frame = 0
        while ContinuousClock.now - stopped < .seconds(2) {
            try await Task.sleep(for: .milliseconds(34))
            frame += 1
            monitor.accept([SoundReading(group: group, windows: frame % 3 == 0 ? 2 : 1,
                                         levels: nil, access: .noEvidence)])
            let elapsed = ContinuousClock.now - stopped
            if monitor.current == nil && cardGone == nil { cardGone = elapsed }
            if !wings.panel.isVisible { hidden = elapsed; break }
            // Check the animated layer heights, not just their destinations.
            let flat = wings.bars.allSatisfy { abs(($0.presentation() ?? $0).bounds.height - 2.5) < 0.02 }
            if flat && dots == nil { dots = elapsed }
            if dots != nil { try #require(flat, "The wave rose again during silence") }
        }
        let settled = try #require(dots)
        let expired = try #require(cardGone)
        let retracted = try #require(hidden)
        #expect(settled <= .milliseconds(400))
        #expect(expired >= .milliseconds(1450) && expired <= .seconds(2))
        #expect(retracted <= .seconds(2))
        print("Time after final sample to dots", settled, "card expiry", expired, "panel hidden", retracted)
    }
}

/// Real holds and natural expiry. Check the presentation during capture to
/// catch any collapse between queued events without adding to the pacing test.
@MainActor
private func recordEventBurst(_ presenter: NotchPanelPresenter, host: NotchHostingView,
                              window: NSWindow, speed: Double) async throws {
    let camera = try #require(host.rootView.content.placement).frame
    let events: [NotchEvent] = [
        .init(kind: .running, title: "xcodebuild", subtitle: "About 1 min left", progress: 0.62),
        .init(kind: .done, title: "xcodebuild", subtitle: "Finished in 4m 12s"),
        .init(kind: .ready, title: "Both ready", subtitle: "xcodebuild · ffmpeg", segments: [true, true])
    ]
    // A suspended Mac cannot produce frames. Only count awake time for
    // the capture deadline, just as in the one-minute idle probe.
    let clock = SuspendingClock()
    let start = clock.now
    presenter.enqueue(events[0])
    try await Task.sleep(for: .milliseconds(250))
    presenter.enqueue(events[1])
    try await Task.sleep(for: .milliseconds(250))
    presenter.enqueue(events[2])
    #expect(clock.now - start < .seconds(1))

    let deadline = start.advanced(by: .seconds(14 / speed))
    var observed: [NotchEvent] = []
    var reachedFullWidth = false
    var collapsedBetweenEvents = false
    var invalidShape = false
    while clock.now < deadline {
        // Derive both axes from a single presentation sample. Reading the
        // progress separately can straddle a display refresh on fast screens.
        let shape = host.presentedPath?.boundingBoxOfPath ?? .zero
        let progress = (shape.width - camera.width) / 112
        if abs(shape.height - camera.height - 52 * progress) > 0.02 ||
            abs(shape.midX + window.frame.minX - camera.midX) > 0.01 ||
            progress < -0.001 || progress > 1.03 { invalidShape = true }
        if let event = presenter.currentEvent, event != observed.last { observed.append(event) }
        if progress >= 0.98 { reachedFullWidth = true }
        if reachedFullWidth && observed.count < events.count && progress < 0.97 {
            collapsedBetweenEvents = true
        }
        if reachedFullWidth && presenter.currentEvent == nil &&
            abs(shape.width - camera.width) < 0.01 && abs(shape.height - camera.height) < 0.01 { break }
        try await Task.sleep(for: .milliseconds(16))
    }
    // The current hold finishes first, then the queued group outcome
    // precedes a routine individual success.
    #expect(observed == [events[0], events[2], events[1]])
    #expect(reachedFullWidth && !collapsedBetweenEvents && !invalidShape)
    try await Task.sleep(for: .milliseconds(450))
    #expect(presenter.currentEvent == nil && window.ignoresMouseEvents)
    let rest = try #require(host.presentedPath).boundingBoxOfPath
    #expect(abs(rest.width - camera.width) < 0.01 && abs(rest.height - camera.height) < 0.01)
}

/// Record only the current process's specified test windows without cursor or
/// audio. Single-window recordings can also sample the host on display ticks.
/// A neutral matte makes transparent areas visible without exposing the desktop.
@MainActor
private final class NotchMovie: NSObject, SCStreamOutput {
    private let host: NSView
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let matte: CIImage
    private let size: CGSize
    private let captureHeight: Int
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var firstTime: Double?
    private var count = 0

    init(host: NSView, url: URL, stripHeight: CGFloat?) throws {
        self.host = host
        let frame = host.convertToBacking(host.bounds)
        let width = 2 * Int(ceil(frame.width / 2))
        // Capture the full window at its native resolution, then crop the
        // unused area below the menu strip without rescaling the event.
        captureHeight = 2 * Int(ceil(frame.height / 2))
        let points = min(stripHeight ?? host.bounds.height, host.bounds.height)
        let height = 2 * Int(ceil(host.convertToBacking(CGSize(width: 0, height: points)).height / 2))
        size = CGSize(width: width, height: height)
        matte = CIImage(color: CIColor(red: 0.80, green: 0.84, blue: 0.89))
            .cropped(to: CGRect(origin: .zero, size: size))
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000]
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        super.init()
        writer.add(input)
    }

    func record(_ window: NSWindow, underlay: NSWindow? = nil, actions: () async throws -> Void) async throws {
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var stream: SCStream?
        var link: CADisplayLink?
        defer {
            link?.invalidate()
            if writer.status == .writing { writer.cancelWriting() }
        }
        if #available(macOS 14.4, *), CGPreflightScreenCaptureAccess() {
            stream = try? await startStream(window, underlay: underlay)
            if let started = stream {
                try? await Task.sleep(for: .milliseconds(300))
                if count == 0 {
                    try? await started.stopCapture()
                    stream = nil
                }
            }
        }
        if stream == nil {
            try #require(underlay == nil, "A two-panel recording needs ScreenCaptureKit access on macOS 14.4+")
            let clock = window.displayLink(target: self, selector: #selector(sampleView))
            clock.add(to: .main, forMode: .common)
            link = clock
        }
        do {
            try await actions()
        } catch {
            try? await stream?.stopCapture()
            throw error
        }
        link?.invalidate()
        try await stream?.stopCapture()
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        try #require(writer.status == .completed && count > 12)
        print("Recorded", count, "frames via", stream == nil ? "AppKit" : "ScreenCaptureKit",
              writer.outputURL.path)
    }

    /// Deliberately block only this opt-in test's main thread, after handing
    /// the animation to Core Animation. A display-link callback cannot run
    /// during this interval. An independent capture queue still can.
    @available(macOS 14.4, *)
    func verifyCompositor(_ window: NSWindow, presenter: NotchPanelPresenter, directory: URL) async throws {
        try #require(CGPreflightScreenCaptureAccess())
        let probe = WidthProbe()
        let queue = DispatchQueue(label: "Arrive.Tests.WidthProbe")
        let stream = try #require(await startStream(window, output: probe, queue: queue))
        var spans: [(String, UInt64, UInt64)] = []
        do {
            try await Task.sleep(for: .milliseconds(350))
            for opening in [true, false] {
                presenter.setPreviewOpen(opening)
                try await Task.sleep(for: .milliseconds(60))
                let begin = mach_absolute_time()
                usleep(120_000)
                spans.append((opening ? "open" : "close", begin, mach_absolute_time()))
                try await Task.sleep(for: .milliseconds(700))
            }
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ms = Double(timebase.numer) / Double(timebase.denom) / 1_000_000
        var csv = "phase,ms_into_main_thread_pause,opaque_width_px\n"
        let readings = probe.readings()
        for (phase, begin, end) in spans {
            let frames = readings.filter { $0.time >= begin && $0.time <= end }
            for frame in frames {
                csv += "\(phase),\(Double(frame.time - begin) * ms),\(frame.width)\n"
            }
            let widths = frames.map(\.width)
            let distinct = Set(widths).count
            print("Main thread paused", phase, Double(end - begin) * ms, "ms. Distinct window widths", distinct, widths)
            #expect(distinct >= 4)
            #expect(zip(widths, widths.dropFirst()).allSatisfy { phase == "open" ? $0 <= $1 : $0 >= $1 })
        }
        try Data(csv.utf8).write(to: directory.appendingPathComponent("compositor.csv"), options: .withoutOverwriting)
    }

    @available(macOS 14.4, *)
    private func startStream(_ window: NSWindow, underlay: NSWindow? = nil, output: SCStreamOutput? = nil,
                             queue: DispatchQueue = .main) async throws -> SCStream? {
        let content = try await SCShareableContent.currentProcess
        guard let own = content.windows.first(where: {
            $0.windowID == CGWindowID(window.windowNumber) && $0.owningApplication?.processID == getpid()
        }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = captureHeight
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        config.showsCursor = false
        config.capturesAudio = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        let filter: SCContentFilter
        if let underlay {
            // An explicit inclusion list omits the desktop, Dock and all other
            // windows. A crop alone would not provide this privacy boundary.
            guard let screen = window.screen, underlay.screen === screen,
                  let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let display = content.displays.first(where: { $0.displayID == number.uint32Value }),
                  let lower = content.windows.first(where: {
                      $0.windowID == CGWindowID(underlay.windowNumber) && $0.owningApplication?.processID == getpid()
                  }) else { return nil }
            filter = SCContentFilter(display: display, including: [own, lower])
            filter.includeMenuBar = false
            config.ignoreShadowsDisplay = true
            config.sourceRect = CGRect(x: window.frame.minX - screen.frame.minX,
                                       y: screen.frame.maxY - window.frame.maxY,
                                       width: window.frame.width, height: window.frame.height)
        } else {
            filter = SCContentFilter(desktopIndependentWindow: own)
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(output ?? self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        return stream
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let frame = sample.imageBuffer,
              let metadata = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = metadata.first?[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete else { return }
        MainActor.assumeIsolated {
            append(CIImage(cvPixelBuffer: frame), at: sample.presentationTimeStamp.seconds)
        }
    }

    @objc private func sampleView(_ sender: CADisplayLink) {
        guard input.isReadyForMoreMediaData,
              let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let image = bitmap.cgImage { append(CIImage(cgImage: image), at: sender.timestamp) }
    }

    private func append(_ image: CIImage, at time: Double) {
        guard time.isFinite, input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
        if firstTime == nil { firstTime = time }
        let stamp = CMTime(seconds: time - (firstTime ?? time), preferredTimescale: 60_000)
        let top = image.transformed(by: CGAffineTransform(translationX: 0, y: size.height - image.extent.maxY))
        context.render(top.composited(over: matte), to: buffer,
                       bounds: CGRect(origin: .zero, size: size), colorSpace: space)
        if adaptor.append(buffer, withPresentationTime: stamp) { count += 1 }
    }
}
#endif

/// An independent check on what the compositor actually supplied during a
/// main-thread stall. Only store opaque widths and Mach display timestamps
/// from the test window. No screenshots, audio, or desktop data are retained.
private final class WidthProbe: NSObject, SCStreamOutput {
    struct Sample {
        let time: UInt64
        let width: Int
    }

    private let lock = NSLock()
    private var samples = [Sample]()

    func readings() -> [Sample] { lock.withLock { samples } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sample.imageBuffer,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let time = info.first?[.displayTime] as? NSNumber,
              let status = info.first?[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(buffer) else { return }
        let y = CVPixelBufferGetHeight(buffer) / 16
        let row = pixels.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
        var width = 0
        for x in 0..<CVPixelBufferGetWidth(buffer) where row[4 * x + 3] >= 128 { width += 1 }
        lock.withLock { samples.append(Sample(time: time.uint64Value, width: width)) }
    }
}
