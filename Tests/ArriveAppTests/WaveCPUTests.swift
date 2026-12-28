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
