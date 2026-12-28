import ArriveAudio
import Foundation

// Audio hardware may wait for a user decision. Neither that wait nor
// synchronous listener removal belongs on the main thread.
private final class OutputWatch: @unchecked Sendable {
    private var handle: UnsafeMutableRawPointer?

    init(_ change: @escaping @MainActor ([SoundClient]) -> Void) {
        handle = ArriveOutputWatch { pointer, count in
            let clients = UnsafeBufferPointer(start: pointer, count: Int(count)).map {
                SoundClient(app: SoundApp(key: String(cString: $0.key), name: String(cString: $0.name),
                                          path: String(cString: $0.path), pid: $0.ownerPID),
                            object: $0.objectID, pid: $0.pid, route: $0.route)
            }
            DispatchQueue.main.async { change(clients) }
        }
    }

    func remove() {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            ArriveOutputUnwatch(handle)
            handle = nil
        }
    }
}

struct SoundTap {
    let rate: Double
    let sampleRate: () -> Double
    let read: (inout [Float], inout UInt32) -> Int32
    let close: () -> Void

    static func open(_ group: SoundGroup) throws -> SoundTap? {
        let objects = group.clients.map(\.object)
        let pids = group.clients.map(\.pid)
        var rate = 0.0
        var failure: Int32 = 0
        guard let session = ArriveSoundStart(objects, pids, Int32(objects.count), &rate, &failure) else {
            if failure == ArriveTapPermissionDenied { throw AudioTapFailure.denied }
            return nil
        }
        return SoundTap(rate: rate, sampleRate: { ArriveSoundSampleRate(session) },
                        read: { ArriveSoundRead(session, &$0, &$1) },
                        close: { ArriveWaveStop(session) })
    }
}

private final class SoundWorker: @unchecked Sendable {
    // Only the revision crosses queues. The tap handles and their state
    // are confined to audioSessionQueue, including teardown after consent.
    private let lock = NSLock()
    private var revision = 0
    private var appliedRevision = 0
    private let now: () -> ContinuousClock.Instant
    private let open: (SoundGroup) throws -> SoundTap?

    init(now: @escaping () -> ContinuousClock.Instant, open: @escaping (SoundGroup) throws -> SoundTap?) {
        self.now = now
        self.open = open
    }

    private final class Tap {
        let session: SoundTap
        let group: SoundGroup
        var last: ContinuousClock.Instant
        var nextCheck: ContinuousClock.Instant
        var received = false
        var silence = WaveSilence()

        init(_ group: SoundGroup, session: SoundTap, now: ContinuousClock.Instant) {
            self.group = group
            self.session = session
            last = now
            nextCheck = now + .seconds(1)
        }
    }
    private var taps: [String: Tap] = [:]
    private var attempted: [String: SoundGroup] = [:]
    private var denied: [String: SoundReading] = [:]

    func replace(_ groups: [SoundGroup]) {
        let ticket = lock.withLock { revision += 1; return revision }
        audioSessionQueue.async { [self] in
            appliedRevision = ticket
            for (key, tap) in taps where !groups.contains(tap.group) { close(key) }
            attempted = attempted.filter { groups.contains($0.value) }
            denied = denied.filter { groups.contains($0.value.group) }
            for group in groups {
                guard lock.withLock({ revision == ticket }) else { return }
                let key = group.app.key
                guard attempted[key] == nil, !group.clients.isEmpty, taps.count < 4 else { continue }
                // No timer can retry a refusal or a stream without buffers.
                attempted[key] = group
                start(group)
            }
        }
    }

    private func start(_ group: SoundGroup, expecting rate: Double? = nil) {
        let session: SoundTap
        do {
            guard let tap = try open(group) else { return }
            session = tap
        } catch AudioTapFailure.denied {
            denied[group.app.key] = SoundReading(group: group, windows: 1, levels: nil,
                                                 access: .denied, finished: true)
            return
        } catch { return }
        // A replacement that still opens at the old rate must not loop.
        if let rate, session.rate != rate {
            session.close()
            return
        }
        taps[group.app.key] = Tap(group, session: session, now: now())
    }

    private func close(_ key: String) {
        taps.removeValue(forKey: key)?.session.close()
    }

    func read() -> [SoundReading] {
        var result: [SoundReading] = []
        for (key, tap) in taps {
            var levels = [Float](repeating: 0, count: 5)
            var windows: UInt32 = 1
            let status = tap.session.read(&levels, &windows)
            let time = now()
            if status < 0 || (status == 0 && tap.last.duration(to: time) >= .seconds(3)) {
                close(key)
                result.append(SoundReading(group: tap.group, windows: 1, levels: nil,
                                           access: status == 0 ? .unverified : nil, finished: true))
                continue
            }
            if status > 0 { tap.received = true }
            if tap.received, time >= tap.nextCheck {
                tap.nextCheck = time + .seconds(1)
                let rate = tap.session.sampleRate()
                if rate > 0, rate != tap.session.rate, lock.withLock({ revision == appliedRevision }) {
                    // Drop pending windows and levels sized for the old rate.
                    // Keep the attempted entry even if the single restart fails.
                    close(key)
                    start(tap.group, expecting: rate)
                    result.append(SoundReading(group: tap.group, windows: 1, levels: nil))
                    continue
                }
            }
            if status > 0 {
                tap.last = time
                let frame = tap.silence.display(levels, exactZero: status == 2, now: time)
                result.append(SoundReading(group: tap.group, windows: windows, levels: frame,
                                           access: tap.silence.access))
            } else {
                // No new frame. Never replay old heights as fresh signal.
                result.append(SoundReading(group: tap.group, windows: windows, levels: nil,
                                           access: .noEvidence, waiting: true))
            }
        }
        // Preserve a refusal across cancelled reads, but don't replay it
        // after a working peer falls quiet. Keep attempted to prevent retries.
        if !denied.isEmpty {
            if result.contains(where: { $0.access == .receiving }) { denied.removeAll() }
            else { result.append(contentsOf: denied.values) }
        }
        return result
    }
}

@MainActor final class SoundCapture: SoundInput {
    private var watch: OutputWatch?
    private let worker: SoundWorker

    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         open: @escaping (SoundGroup) throws -> SoundTap? = SoundTap.open) {
        worker = SoundWorker(now: now, open: open)
    }

    func observe(_ changed: @escaping @MainActor ([SoundClient]) -> Void) {
        watch = OutputWatch(changed)
    }
    func replace(_ groups: [SoundGroup]) { worker.replace(groups) }

    func readings() async -> [SoundReading] {
        await withCheckedContinuation { reply in
            audioSessionQueue.async { [worker] in reply.resume(returning: worker.read()) }
        }
    }

    func close() {
        watch?.remove()
        watch = nil
        worker.replace([])
    }

    deinit {
        watch?.remove()
        worker.replace([])
    }
}
