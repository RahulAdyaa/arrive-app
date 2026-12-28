import AppKit
import Testing
@testable import Arrive

@MainActor struct WaveStopTests {
    private let chrome = SoundApp(key: "com.google.Chrome", name: "Chrome", path: "", pid: 32)
    private func group(route: UInt64 = 1) -> SoundGroup {
        SoundGroup(app: chrome, clients: [SoundClient(app: chrome, object: 1, pid: 33, route: route)])
    }

    private let camera = NotchPlacement(display: NSRect(x: 0, y: 0, width: 1500, height: 980), safeTop: 32,
        left: NSRect(x: 0, y: 948, width: 650, height: 32),
        right: NSRect(x: 850, y: 948, width: 650, height: 32))

    private func dots(_ wings: WaveWings) -> Bool {
        wings.bars.allSatisfy { $0.bounds.height == 2.5 }
    }

    // Offsets from the local Chrome stop check, including the last nonzero
    // read after each page marker. All four then produced exact zeros.
    enum Stop: Int, CaseIterable { case pause = 89, end = 4, close = 88, gap = 53 }

    @Test(arguments: Stop.allCases)
    func chromeStop(_ stop: Stop) async throws {
        _ = NSApplication.shared
        let marker = ContinuousClock.now
        var time = marker
        var status: Int32 = 1
        var windows: UInt32 = (1 << 21) - 1
        let capture = SoundCapture(now: { time }, open: { _ in
            SoundTap(rate: 48_000, sampleRate: { 48_000 }, read: { values, bits in
                if status == 1 { values = [1, 1, 1, 1, 1] }
                bits = windows
                return status
            }, close: {})
        })
        let input = PermissionInput()
        let monitor = SoundMonitor(input: input, now: { time })
        let wings = WaveWings(orderFront: false)
        let wave = MusicWave(surface: wings, sampler: WaveCapture(open: { _ in
            Issue.record("Unexpected music-only tap")
            return nil
        }))
        defer { wave.disable(); monitor.disable(); capture.close(); wings.hide(animated: false) }
        monitor.enable()
        input.snapshot?(group().clients)
        capture.replace([group()])
        monitor.accept(await capture.readings())
        try #require(monitor.current == chrome)
        let player = WavePlayer(source: .other, pid: chrome.pid, sound: chrome)
        func show(covered: Bool) {
            wave.update(player: player, playing: true, placement: camera, covered: covered,
                        reduceMotion: false, lowPower: false, shared: monitor)
        }
        show(covered: false)
        #expect(dots(wings))
        time = marker + .milliseconds(stop.rawValue)
        windows = 1
        monitor.accept(await capture.readings())
        try #require(wings.bars.allSatisfy { $0.bounds.height == 17 })

        status = 2
        for frame in 1...60 {
            let elapsed = stop.rawValue + 34 * frame
            time = marker + .milliseconds(elapsed)
            windows = frame.isMultiple(of: 3) ? 2 : 1
            if stop == .close && elapsed >= 1471 {
                input.snapshot?([])
                monitor.accept([])
            } else {
                monitor.accept(await capture.readings())
            }
            if frame == 1 {
                let fall = try #require(wings.bars.first?.animation(forKey: "bounds"))
                #expect(Double(elapsed) / 1000 + fall.duration <= 0.4)
            }
            if frame == 16 { show(covered: true); show(covered: false) }
            #expect(dots(wings))
            #expect(monitor.current == (frame * 34 < 1500 ? chrome : nil))
        }
    }

    @Test func sharedTitleRemembersSignalAcrossCoverRouteChangeAndClientLoss() async throws {
        _ = NSApplication.shared
        let input = PermissionInput()
        let monitor = SoundMonitor(input: input)
        let wings = WaveWings(orderFront: false)
        let wave = MusicWave(surface: wings, sampler: WaveCapture(open: { _ in nil }))
        defer { wave.disable(); monitor.disable(); wings.hide(animated: false) }
        monitor.enable()
        monitor.title(MusicTrack(source: .browser(.youtube), title: "Test", artist: "",
                                 isPlaying: true, canControl: true), since: .now, playingApps: [])
        func show(_ pid: pid_t, covered: Bool = false, reduced: Bool = false) {
            wave.update(player: WavePlayer(source: .youtube, pid: pid), playing: true, placement: camera,
                        covered: covered, reduceMotion: reduced, lowPower: true, shared: monitor)
        }
        let frame = SoundReading(group: group(), windows: 1, levels: [1, 1, 1, 1, 1], access: .receiving)
        input.snapshot?(group().clients)
        show(chrome.pid, covered: true)
        monitor.accept([frame])
        input.snapshot?([])
        show(chrome.pid)
        #expect(dots(wings))
        input.snapshot?(group().clients)
        monitor.accept([frame])
        #expect(wings.bars.first?.bounds.height == 17)
        // A title can remain busy while the next video loads. The same
        // player must not jump back to the fallback at the help threshold.
        var silence = WaveSilence()
        let start = ContinuousClock.now
        for ms in [0, 1_500, 2_999, 3_000, 4_000] {
            let values = silence.display([0, 0, 0, 0, 0], exactZero: true, now: start + .milliseconds(ms))
            monitor.accept([SoundReading(group: group(), windows: 2, levels: values, access: silence.access)])
            show(chrome.pid)
            #expect(dots(wings))
        }
        monitor.accept([frame])
        #expect(wings.bars.first?.bounds.height == 17)
        input.snapshot?(group(route: 2).clients)
        #expect(dots(wings)) // The replacement may fail to open.
        input.snapshot?(group().clients)
        monitor.accept([frame])
        // No further callbacks at all, even from a waiting tap.
        try await Task.sleep(for: .milliseconds(200))
        #expect(dots(wings))
        #expect(monitor.current == nil)
        show(chrome.pid, reduced: true)
        #expect(dots(wings))
        show(chrome.pid + 1, reduced: true)
        #expect(wings.bars.contains { $0.bounds.height > 10 })
        show(chrome.pid, reduced: true)
        #expect(dots(wings))
        #expect(wings.bars.allSatisfy { $0.animationKeys()?.isEmpty != false })
    }

    @Test(arguments: [WaveSource.appleMusic, .spotify, .youtube, .youtubeMusic])
    func musicOnlyTrackGapPauseAndResume(_ source: WaveSource) async throws {
        _ = NSApplication.shared
        // End a burst with zeros, missing buffers, or an invalidated client.
        let end: Int32 = source == .spotify ? 0 : source == .appleMusic ? -1 : 2
        let capture = WaveCapture(open: { _ in
            var first = true
            return WaveTap(read: { levels in
                guard first else { return end }
                first = false
                levels = [1, 1, 1, 1, 1]
                return 1
            }, close: {})
        })
        let wings = WaveWings(orderFront: false)
        let wave = MusicWave(surface: wings, sampler: capture)
        defer { wave.disable(); wings.hide(animated: false) }
        func play(_ playing: Bool, covered: Bool = false) {
            wave.update(player: WavePlayer(source: source, pid: 33), playing: playing, placement: camera,
                        covered: covered, reduceMotion: false, lowPower: false)
        }
        play(true)
        #expect(wings.bars.contains { $0.bounds.height > 10 })
        for _ in 0..<2 {
            for _ in 0..<100 where wings.bars[0].bounds.height != 17 {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(wings.bars[0].bounds.height == 17)
            let start = ContinuousClock.now
            for _ in 0..<60 where !dots(wings) { try await Task.sleep(for: .milliseconds(5)) }
            try #require(dots(wings))
            let fall = try #require(wings.bars[0].animation(forKey: "bounds"))
            #expect(start.duration(to: .now) + .seconds(fall.duration) <= .milliseconds(400))
            play(true, covered: true)
            play(true)
            #expect(dots(wings))
            play(false)
            #expect(dots(wings))
            play(true)
            #expect(dots(wings))
        }
    }
}
