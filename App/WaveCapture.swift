import ArriveAudio
import Foundation

/// Evidence from an existing tap, never a query of the user's privacy settings.
enum AudioCaptureAccess: Equatable, Sendable {
    case noEvidence, receiving, unverified, denied
}

enum AudioTapFailure: Error { case idle, unavailable, denied }

/// A muted tap can still deliver valid stereo buffers. Only exact zeros
/// count here. Quiet passages whose display levels round to zero are live.
struct WaveSilence {
    private var firstZero: ContinuousClock.Instant?
    private(set) var access = AudioCaptureAccess.noEvidence

    mutating func display(_ levels: [Float], exactZero: Bool,
                          now: ContinuousClock.Instant = .now) -> [Float]? {
        guard exactZero else {
            firstZero = nil
            access = .receiving
            return levels
        }
        let start = firstZero ?? now
        firstZero = start
        let sustained = start.duration(to: now) >= .seconds(3)
        // A tap can start successfully and deliver only zeros after refusal.
        // A muted source looks identical. Never call this a denial.
        access = sustained ? .unverified : .noEvidence
        // Only actual signal can supply a frame. The renderer distinguishes
        // a stopped player from one that has never had usable input.
        return nil
    }
}

// Old and shared sessions cross the same queue on settings transitions.
// A pending legacy start must finish and close before a shared tap opens.
let audioSessionQueue = DispatchQueue(label: "Arrive.audio.sessions", qos: .userInitiated)

struct WaveTap {
    let read: (inout [Float]) -> Int32
    let close: () -> Void

    static func open(_ player: WavePlayer) throws -> WaveTap? {
        let id = player.source.bundleID
        let status = ArriveWaveHasOutput(player.pid, id)
        if status == 0 { throw AudioTapFailure.idle }
        guard status > 0 else { return nil }
        var failure: Int32 = 0
        guard let session = ArriveWaveStart(player.pid, id, &failure) else {
            if failure == ArriveTapSourceChanged { throw AudioTapFailure.idle }
            if failure == ArriveTapPermissionDenied { throw AudioTapFailure.denied }
            throw AudioTapFailure.unavailable
        }
        return WaveTap(read: { ArriveWaveRead(session, &$0) }, close: { ArriveWaveStop(session) })
    }
}

/// A single serial owner for the opaque tap. No AppKit work, consent waits
/// or device discovery ever run inside a real-time callback.
private final class WaveWorker: @unchecked Sendable {
    enum Sample { case levels([Float]?, AudioCaptureAccess), waiting, idle, unavailable(AudioCaptureAccess) }

    private let queue = audioSessionQueue
    private let open: (WavePlayer) throws -> WaveTap?
    private let now: () -> ContinuousClock.Instant
    private var session: WaveTap?
    private var blocked: (player: WavePlayer, access: AudioCaptureAccess)?
    private var lastBuffer = ContinuousClock.now
    private var silence = WaveSilence()

    init(now: @escaping () -> ContinuousClock.Instant, open: @escaping (WavePlayer) throws -> WaveTap?) {
        self.now = now
        self.open = open
    }

    func stop(reset: Bool = false) {
        queue.async { [self] in
            close()
            if reset { blocked = nil }
        }
    }

    private func close() {
        session?.close()
        session = nil
        silence = WaveSilence()
    }

    // Enqueue on the main actor before suspending, so a subsequent stop
    // is always behind this read, even when a prompt is still outstanding.
    @MainActor func sample(_ player: WavePlayer) async -> Sample {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                reply.resume(returning: read(player))
            }
        }
    }

    private func read(_ player: WavePlayer) -> Sample {
        if let blocked, blocked.player == player { return .unavailable(blocked.access) }
        blocked = nil
        if session == nil {
            do { session = try open(player) }
            catch AudioTapFailure.idle { return .idle }
            catch {
                // A denied prompt must not recur on every hover or timer tick.
                let access: AudioCaptureAccess = error as? AudioTapFailure == .denied ? .denied : .noEvidence
                blocked = (player, access)
                return .unavailable(access)
            }
            lastBuffer = now()
        }
        guard let session else { return .unavailable(.noEvidence) }
        var levels = [Float](repeating: 0, count: 5)
        let result = session.read(&levels)
        switch result {
        case 1, 2:
            lastBuffer = now()
            let values = silence.display(levels, exactZero: result == 2, now: lastBuffer)
            return .levels(values, silence.access)
        case 0:
            // A running stream of actual zeros is fresh data. If the tap
            // never delivers buffers, don't hold an idle device indefinitely.
            guard lastBuffer.duration(to: now()) >= .seconds(3) else { return .waiting }
            close()
            blocked = (player, .unverified)
            return .unavailable(.unverified)
        default:
            close()
            return .idle
        }
    }
}

@MainActor
final class WaveCapture: WaveSampling {
    private let worker: WaveWorker
    private var loop: Task<Void, Never>?
    var accessChanged: ((AudioCaptureAccess) -> Void)?

    init(now: @escaping () -> ContinuousClock.Instant = { .now },
         open: @escaping (WavePlayer) throws -> WaveTap? = WaveTap.open) {
        worker = WaveWorker(now: now, open: open)
    }

    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void) {
        if loop != nil { stop() }
        loop = Task { [weak self, worker] in
            var reported: AudioCaptureAccess?
            @MainActor func report(_ access: AudioCaptureAccess) {
                guard access != reported else { return }
                reported = access
                self?.accessChanged?(access)
            }
            while !Task.isCancelled {
                let sample = await worker.sample(player)
                guard !Task.isCancelled else { return }
                var delay: Duration = .milliseconds(34)
                switch sample {
                case .levels(let levels, let access):
                    report(access)
                    deliver(levels)
                case .waiting:
                    break // MusicWave expires the last frame even if reads stall.
                case .idle:
                    report(.noEvidence)
                    deliver(nil)
                    delay = .milliseconds(750)
                case .unavailable(let access):
                    report(access)
                    deliver(nil)
                    return
                }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        worker.stop()
    }

    func reset() { worker.stop(reset: true) }

    deinit {
        loop?.cancel()
        worker.stop()
    }
}
