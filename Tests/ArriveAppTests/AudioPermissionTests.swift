import Foundation
import Testing
@testable import Arrive

@MainActor final class PermissionInput: SoundInput {
    var starts = 0
    var closes = 0
    var snapshot: (@MainActor ([SoundClient]) -> Void)?
    var replacements: [[SoundGroup]] = []
    func observe(_ changed: @escaping @MainActor ([SoundClient]) -> Void) {
        starts += 1
        snapshot = changed
    }
    func replace(_ groups: [SoundGroup]) { replacements.append(groups) }
    func readings() async -> [SoundReading] { [] }
    func close() {
        closes += 1
        snapshot = nil
    }
}

@MainActor private final class PermissionSurface: WaveSurface {
    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool) {}
    func levels(_ values: [Float]?) {}
    func hide(animated: Bool) {}
}

@MainActor struct AudioPermissionTests {
    private let player = WavePlayer(source: .spotify, pid: 22)
    private func group(_ key: String, _ id: UInt32 = 1) -> SoundGroup {
        let app = SoundApp(key: key, name: key, path: "", pid: 22)
        return SoundGroup(app: app, clients: [SoundClient(app: app, object: id, pid: 22, route: 1)])
    }

    @Test func onlyAnExplicitRefusalReportsDeniedAndItDoesNotReopen() async throws {
        var attempts = 0
        let input = SoundCapture(open: { group in
            attempts += 1
            if group.app.key == "denied" { throw AudioTapFailure.denied }
            return nil
        })
        defer { input.close() }
        let refused = group("denied")
        let unavailable = group("unavailable", 2)
        input.replace([refused])
        let first = try #require(await input.readings().first)
        #expect(first.finished && first.access == .denied)
        input.replace([refused, unavailable])
        let next = await input.readings()
        #expect(next.map(\.access) == [.denied])
        #expect(attempts == 2)
        input.replace([unavailable])
        #expect(await input.readings().isEmpty)
        #expect(attempts == 2)
    }

    @Test func quietPeerDoesNotReplayARefusalAfterSignal() async throws {
        var attempts = 0
        var status: Int32 = 2
        let input = SoundCapture(open: { group in
            attempts += 1
            if group.app.key == "refused" { throw AudioTapFailure.denied }
            return SoundTap(rate: 48_000, sampleRate: { 48_000 }, read: { _, _ in status }, close: {})
        })
        defer { input.close() }
        let both = [group("refused"), group("playing", 2)]
        input.replace(both)
        #expect(await input.readings().contains { $0.access == .denied })
        status = 1
        #expect(await input.readings().contains { $0.access == .receiving })
        status = 2
        input.replace(both)
        let quiet = await input.readings()
        #expect(quiet.map(\.access) == [.noEvidence])
        #expect(attempts == 2)
    }

    @Test func missingBuffersAndZeroOnlyStreamsAreAmbiguous() async throws {
        // Advance the simulated clock only between completed worker reads.
        var time = ContinuousClock.now
        var status: Int32 = 0
        let input = SoundCapture(now: { time }, open: { _ in
            SoundTap(rate: 48_000, sampleRate: { 48_000 }, read: { _, _ in status }, close: {})
        })
        defer { input.close() }
        input.replace([group("waiting")])
        _ = await input.readings()
        time += .milliseconds(2_999)
        let pending = try #require(await input.readings().first)
        #expect(!pending.finished && pending.access == .noEvidence)
        time += .milliseconds(1)
        let timeout = try #require(await input.readings().first)
        #expect(timeout.finished && timeout.access == .unverified)
        #expect(await input.readings().isEmpty)

        status = 2
        input.replace([group("silent")])
        #expect(await input.readings().first?.access == .noEvidence)
        time += .milliseconds(2_999)
        #expect(await input.readings().first?.access == .noEvidence)
        time += .milliseconds(1)
        let silent = try #require(await input.readings().first)
        #expect(!silent.finished && silent.access == .unverified && silent.levels == nil)
        status = 1 // Nonzero data even when display heights round to zero.
        #expect(await input.readings().first?.access == .receiving)
        status = 0
        #expect(await input.readings().first?.access == .noEvidence)
        status = 2
        #expect(await input.readings().first?.access == .noEvidence)
        time += .seconds(4)
        #expect(await input.readings().first?.access == .unverified)
        status = -1
        let invalid = try #require(await input.readings().first)
        #expect(invalid.finished && invalid.access == nil)
    }

    @Test func mixedSourcesDeduplicateAndRetryPreservesTheWaveSubscription() {
        let input = PermissionInput()
        let monitor = SoundMonitor(input: input)
        let first = group(player.source.bundleID)
        let other = group("other", 2)
        var updates: [AudioCaptureAccess] = []
        monitor.accessChanged = { updates.append($0) }
        monitor.enable()
        monitor.retry()
        #expect(input.replacements.isEmpty)
        input.snapshot?(first.clients + other.clients)
        let muted = SoundReading(group: other, windows: 1, levels: nil, access: .unverified)
        let healthy = SoundReading(group: first, windows: 1, levels: [1, 0, 0, 0, 0], access: .receiving)
        let denied = SoundReading(group: other, windows: 1, levels: nil, access: .denied, finished: true)
        monitor.accept([muted, healthy])
        monitor.accept([healthy, muted])
        monitor.accept([denied, healthy])
        monitor.accept([denied])
        monitor.accept([denied])
        #expect(updates == [.receiving, .denied])
        var levels: [Float]?
        monitor.start(player) { levels = $0 }
        monitor.retry()
        #expect(input.replacements == [[other, first], [], [other, first]])
        monitor.accept([healthy])
        #expect(levels == healthy.levels)
        input.snapshot?(other.clients)
        monitor.accept([healthy, muted])
        input.snapshot?([])
        #expect(updates == [.receiving, .denied, .receiving, .unverified, .noEvidence])
        monitor.disable()
        monitor.accept([denied])
        monitor.retry()
        #expect(updates.last == .noEvidence && input.replacements.count == 5)
    }

    @Test func legacyRefusalStaysBlockedUntilExplicitRetry() async throws {
        var starts = 0
        let capture = WaveCapture(open: { _ in
            starts += 1
            if starts == 1 { throw AudioTapFailure.denied }
            return WaveTap(read: { _ in 1 }, close: {})
        })
        var updates: [AudioCaptureAccess] = []
        capture.accessChanged = { updates.append($0) }
        let wave = MusicWave(surface: PermissionSurface(), sampler: capture)
        defer { wave.disable() }
        let placement = try #require(NotchPlacement(display: CGRect(x: 0, y: 0, width: 1500, height: 980),
            safeTop: 32, left: CGRect(x: 0, y: 948, width: 650, height: 32),
            right: CGRect(x: 850, y: 948, width: 650, height: 32)))
        func update(covered: Bool = false) {
            wave.update(player: player, playing: true, placement: placement, covered: covered,
                        reduceMotion: false, lowPower: false)
        }
        update()
        for _ in 0..<100 where updates.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(updates == [.denied])
        update(covered: true)
        update()
        for _ in 0..<100 where updates.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(starts == 1 && updates.last == .denied)
        wave.retry()
        update()
        for _ in 0..<100 where updates.last != .receiving { try await Task.sleep(for: .milliseconds(10)) }
        #expect(starts == 2 && updates.last == .receiving)
    }

    @Test func legacyUnavailableAndMissingBuffersDoNotClaimDenial() async throws {
        for unavailable in [true, false] {
            var time = ContinuousClock.now
            let capture = WaveCapture(now: { time }, open: { _ in
                if unavailable { throw AudioTapFailure.unavailable }
                return WaveTap(read: { _ in time += .seconds(3); return 0 }, close: {})
            })
            defer { capture.stop() }
            var updates: [AudioCaptureAccess] = []
            capture.accessChanged = { updates.append($0) }
            capture.start(player) { _ in }
            for _ in 0..<100 where updates.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            #expect(updates == [unavailable ? .noEvidence : .unverified])
        }
    }
}
