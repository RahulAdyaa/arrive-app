import AppKit
import Darwin
import Testing
@testable import Arrive
import WaveCPUDSP

/// Inject the signal after playback detection. Process CPU includes five-band
/// DSP, delivery, layer updates and animation setup. It excludes Core Audio
/// device I/O, discovery, WindowServer and GPU work.
@MainActor private final class SyntheticWave: WaveSampling {
    private var task: Task<Void, Never>?
    private(set) var updates = 0

    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {
        let worker = DispatchQueue(label: "Arrive.wave.benchmark", qos: .userInitiated)
        task = Task { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now
            while !Task.isCancelled {
                let levels: [Float] = await withCheckedContinuation { response in
                    worker.async {
                        var bands = [Float](repeating: 0, count: 5)
                        WaveCPUSample(1, &bands)
                        response.resume(returning: bands)
                    }
                }
                guard !Task.isCancelled else { return }
                self?.updates += 1
                deliver(levels)
                deadline += .nanoseconds(33_333_334)
                if deadline < clock.now { deadline = clock.now + .nanoseconds(33_333_334) }
                do { try await clock.sleep(until: deadline) } catch { return }
            }
        }
    }

    func stop() { task?.cancel(); task = nil }
    func reset() { stop() }
}

private func waveCPUSeconds() throws -> Double {
    var usage = rusage()
    try #require(getrusage(RUSAGE_SELF, &usage) == 0)
    func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// Run this test alone in separate release
/// processes with ARRIVE_WAVE_CPU=off and ARRIVE_WAVE_CPU=on. Only "on" opens
/// the click-through wave. "low" opens it as in Low Power Mode, without changing
/// the Mac's own mode. ARRIVE_WAVE_CPU_SECONDS shortens the five minutes. No app delegate, player, microphone or tap is used.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_WAVE_CPU"] != nil))
@MainActor func measureWaveCPU() async throws {
    let mode = try #require(ProcessInfo.processInfo.environment["ARRIVE_WAVE_CPU"])
    try #require(["on", "low", "off"].contains(mode))
    let enabled = mode != "off"
    let seconds = ProcessInfo.processInfo.environment["ARRIVE_WAVE_CPU_SECONDS"].flatMap(Double.init) ?? 300
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first { candidate in
        guard let id = candidate.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return false }
        return CGDisplayIsBuiltin(id.uint32Value) != 0 && NotchPlacement(screen: candidate) != nil
    }, "The benchmark needs a built-in notched display.")
    let placement = try #require(NotchPlacement(screen: screen))
    let wings = WaveWings()
    let signal = SyntheticWave()
    let wave = MusicWave(surface: wings, sampler: signal)
    defer { wave.disable(); wings.hide(animated: false) }
    wave.update(player: enabled ? WavePlayer(source: .appleMusic, pid: 0) : nil,
                playing: enabled, placement: placement, covered: false, reduceMotion: false, lowPower: mode == "low")
    try await Task.sleep(for: .seconds(2))
    try #require(wings.panel.isVisible == enabled)
    try #require((signal.updates > 0) == enabled)
    let initial = signal.updates
    let start = ContinuousClock.now
    let before = try waveCPUSeconds()
    try await Task.sleep(for: .seconds(seconds))
    let cpu = try waveCPUSeconds() - before
    let duration = start.duration(to: .now)
    let wall = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    let count = signal.updates - initial
    print("wave=\(mode) wall_s=\(wall) cpu_s=\(cpu) core_percent=\(100 * cpu / wall) updates=\(count)")
    #expect(wall >= seconds)
    #expect(wings.panel.isVisible == enabled)
    #expect(enabled ? Double(count) / wall > 29 : count == 0)
}

/// The working sign against an empty notch, in turns, with the look for a
/// hidden menu bar every three seconds. The dots are drawn by the window
/// server, so its time counts too, although other apps share it.
/// ARRIVE_WORK_CPU is the length of each turn in seconds.
@Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_WORK_CPU"] != nil))
@MainActor func measureWorkCPU() async throws {
    let seconds = try #require(ProcessInfo.processInfo.environment["ARRIVE_WORK_CPU"].flatMap(Double.init))
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first { NotchPlacement(screen: $0) != nil })
    let placement = try #require(NotchPlacement(screen: screen))
    func windowServer() throws -> Double {
        let ps = Process(), output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "time=,comm="]
        ps.standardOutput = output
        try ps.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        let line = try #require(text.split(separator: "\n").first { $0.hasSuffix("/WindowServer") })
        let time = try #require(line.split(separator: " ").first)
        return time.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }
    let wings = WorkWings()
    defer { wings.hide(animated: false) }
    let look = ContinuousClock().measure { _ = AgentFinder.found() }
    print("finding agents: \(look)")
    var results: [String: [Double]] = [:]
    // Short turns and the middle value, because other apps draw as well.
    for turn in 0..<18 {
        let mode = ["off", "moving", "still"][turn % 3]
        if mode == "off" { wings.hide(animated: false) }
        else { wings.show(placement: placement, sign: WorkSign(provider: .claude, count: 1), still: mode == "still") }
        try await Task.sleep(for: .milliseconds(400))
        let own = try waveCPUSeconds(), server = try windowServer(), start = ContinuousClock.now
        while start.duration(to: .now) < .seconds(seconds) {
            try await Task.sleep(for: .seconds(min(3, seconds)))
            if mode != "off" { _ = NotchMenuVisibility.hiddenInFullScreen(on: screen) }
        }
        let wall = start.duration(to: .now) / .seconds(1)
        results[mode + " own", default: []].append(100 * (try waveCPUSeconds() - own) / wall)
        results[mode + " window server", default: []].append(100 * (try windowServer() - server) / wall)
    }
    for (name, values) in results.sorted(by: { $0.key < $1.key }) {
        let sorted = values.sorted()
        print(String(format: "work: %@ middle %.2f %%, lowest %.2f %%", name, sorted[sorted.count / 2], sorted[0]))
    }
}
