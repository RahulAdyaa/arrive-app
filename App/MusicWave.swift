import AppKit

struct WavePlayer: Equatable, Sendable {
    let source: WaveSource
    let pid: pid_t
    var sound: SoundApp?
}

@MainActor
protocol WaveSampling: AnyObject {
    func start(_ player: WavePlayer, deliver: @escaping @MainActor ([Float]?) -> Void)
    func stop()
    func reset()
    func hasSignal(for player: WavePlayer) -> Bool
}

extension WaveSampling {
    func hasSignal(for player: WavePlayer) -> Bool { false }
}

@MainActor
protocol WaveLevels: AnyObject {
    func levels(_ values: [Float]?)
}

@MainActor
protocol WaveSurface: WaveLevels {
    func setPlayer(_ player: WavePlayer?, heardSignal: Bool)
    func setCover(_ cover: SongCover?)
    func setWork(_ sign: WorkSign?)
    func show(placement: NotchPlacement, source: WaveSource, paused: Bool, reduceMotion: Bool)
    func hide(animated: Bool)
}

extension WaveSurface {
    func setPlayer(_ player: WavePlayer?, heardSignal: Bool) {}
    func setCover(_ cover: SongCover?) {}
    func setWork(_ sign: WorkSign?) {}
}
extension WaveWings: WaveSurface {}

/// One listener at a time: the resting notch, or the open music view. Keep the
/// pause deadline independent of temporary owners (hover, alerts, details and
/// full-screen windows).
@MainActor
final class MusicWave {
    private let surface: WaveSurface
    private let sampler: WaveSampling
    private let pauseDuration: Duration
    private weak var view: WaveLevels?
    private var player: WavePlayer?
    private var playing = false
    private var pause: Task<Void, Never>?
    private var sampling: WavePlayer?
    private var shared: WaveSampling?
    private var generation = 0
    private var frameDeadline: ContinuousClock.Instant?
    private var expiry: Task<Void, Never>?
    /// Low Power Mode draws every second frame, about 15 a second. Listening
    /// goes on as usual, so switching the mode needs no restart.
    private var lowPower = false
    private var skipped: [Float]?
    private var skipsNext = false
    /// The music is beside the camera.
    private(set) var isVisible = false
    /// It left after a pause, with no update from outside.
    var onHide: (() -> Void)?

    init(surface: WaveSurface, sampler: WaveSampling, pauseDuration: Duration = .seconds(3)) {
        self.surface = surface
        self.sampler = sampler
        self.pauseDuration = pauseDuration
    }

    private func stopSampling() {
        guard sampling != nil else { return }
        generation += 1
        expiry?.cancel()
        expiry = nil
        frameDeadline = nil
        sampling = nil
        skipped = nil
        skipsNext = false
        (shared ?? sampler).stop()
        view?.levels(nil)
    }

    func setWork(_ sign: WorkSign?) { surface.setWork(sign) }

    // The next update restarts an eligible legacy player. Shared taps
    // have their own lifetime and are retried by SoundMonitor instead.
    func retry() {
        guard shared == nil else { return }
        stopSampling()
        sampler.reset()
    }

    func disable() {
        stopSampling()
        pause?.cancel()
        pause = nil
        player = nil
        surface.setPlayer(nil, heardSignal: false)
        surface.setCover(nil)
        playing = false
        (shared ?? sampler).reset()
        shared = nil
        isVisible = false
        surface.hide(animated: true)
    }

    func update(player next: WavePlayer?, playing: Bool, placement: NotchPlacement?,
                covered: Bool, reduceMotion: Bool, lowPower: Bool, shared nextSampler: WaveSampling? = nil,
                cover: SongCover? = nil, view nextView: WaveLevels? = nil) {
        if view !== nextView {
            stopSampling()
            view = nextView
        }
        if shared !== nextSampler {
            stopSampling()
            shared = nextSampler
        }
        if next != player || playing {
            pause?.cancel()
            pause = nil
        } else if self.playing && next != nil {
            let duration = pauseDuration
            pause = Task { [weak self] in
                do { try await Task.sleep(for: duration) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.pause = nil
                self.isVisible = false
                self.surface.hide(animated: true)
                self.onHide?()
            }
        }
        player = next
        // A plain card already qualified on audible windows. A shared tap
        // may also have heard its first signal while the notch was covered.
        let heard = next.map { $0.sound != nil || shared?.hasSignal(for: $0) == true } ?? false
        surface.setPlayer(next, heardSignal: heard)
        surface.setCover(next == nil ? nil : cover)
        self.playing = playing
        self.lowPower = lowPower
        let still = reduceMotion
        let open = nextView != nil && next != nil
        let visible = !open && !covered && placement != nil && next != nil && (playing || pause != nil)
        if !(visible || open) || still || !playing || sampling != next { stopSampling() }
        isVisible = visible
        if visible, let placement, let next {
            surface.show(placement: placement, source: next.source, paused: !playing, reduceMotion: still)
        } else {
            // The hover and event host sits above the wave. Detach the bars
            // immediately, but let the wings retract under the opening panel.
            surface.hide(animated: placement != nil && !still)
        }
        guard visible || open, let next, playing, !still, sampling == nil else { return }
        sampling = next
        (view ?? surface).levels(nil)
        (shared ?? sampler).start(next) { [weak self, generation] values in
            guard let self, self.generation == generation else { return }
            self.render(values)
        }
    }

    // Leave room for the 180 ms fall, even if the serial audio queue is
    // busy opening another tap. Only a fresh frame extends this deadline.
    private func render(_ values: [Float]?) {
        draw(values)
        guard values != nil else { frameDeadline = nil; return }
        // A frame that isn't drawn still says that the signal goes on.
        frameDeadline = .now + .milliseconds(120)
        guard expiry == nil else { return }
        expiry = Task { [weak self] in
            while let end = self?.frameDeadline {
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                if self?.frameDeadline == end {
                    self?.draw(nil)
                    self?.frameDeadline = nil
                }
            }
            self?.expiry = nil
        }
    }

    /// The first frame and the end of the signal are drawn at once. A beat in
    /// a skipped frame shows in the next one.
    private func draw(_ values: [Float]?) {
        if lowPower, skipsNext, let values {
            skipsNext = false
            skipped = values
            return
        }
        var values = values
        if let last = skipped, let next = values, last.count == next.count { values = zip(last, next).map(max) }
        skipped = nil
        skipsNext = values != nil
        (view ?? surface).levels(values)
    }
}
