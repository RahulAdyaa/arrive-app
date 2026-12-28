import AppKit
import HubCore

extension ActivityKey {
    var clockSymbol: String? {
        switch source {
        case "arrive.timer": return "timer"
        case "arrive.alarm": return "alarm"
        case "arrive.stopwatch": return "stopwatch"
        default: return nil
        }
    }
    var isClock: Bool { clockSymbol != nil }
}

enum ClockText {
    static var nextSecond: TimeInterval {
        1 - Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
    }

    static func time(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
    }

    static func digits(_ interval: TimeInterval) -> String {
        let s = Int(min(1e12, max(0, interval)))
        return s < 3600 ? String(format: "%02d:%02d", s / 60, s % 60)
            : String(format: "%lld:%02d:%02d", Int64(s / 3600), s / 60 % 60, s % 60)
    }
}

struct ClockRing: Equatable {
    let key: ActivityKey
    let headline: String
    let title: String
    let subtitle: String?

    init(key: ActivityKey, headline: String, title: String, subtitle: String? = nil) {
        self.key = key
        self.headline = headline
        self.title = title
        self.subtitle = subtitle
    }
}

/// One sound source for the entire queue. Each item gets its own hold only
/// when it becomes current. Removing several rows never briefly plays a removed item.
@MainActor
final class ClockRinger {
    private var queue: [ClockRing] = []
    private var repeatTimer: Timer?
    private var expiry: Timer?
    private var sound: NSSound?
    var current: ClockRing? { queue.first }
    var changed: (() -> Void)?
    var play: (() -> Void)?

    func enqueue(_ ring: ClockRing) {
        guard !queue.contains(where: { $0.key == ring.key }) else { return }
        queue.append(ring)
        if queue.count == 1 { advance() }
    }

    func dismiss(_ keys: Set<ActivityKey>) {
        let prior = current
        queue.removeAll { keys.contains($0.key) }
        if current != prior { advance() }
    }

    private func advance() {
        stopPlayback()
        if current != nil {
            let deadline = Date().addingTimeInterval(60)
            chime()
            let pulse = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                // The final pulse can share a run-loop turn with expiry.
                // Only the next queued clock may sound at the handoff.
                if Date() < deadline { MainActor.assumeIsolated { self?.chime() } }
            }
            pulse.fireDate = Date().addingTimeInterval(3)
            repeatTimer = pulse
            RunLoop.main.add(pulse, forMode: .common)
            let timeout = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let key = self?.current?.key { self?.dismiss([key]) }
                }
            }
            expiry = timeout
            RunLoop.main.add(timeout, forMode: .common)
        }
        changed?()
    }

    private func chime() {
        if let play { play(); return }
        if sound == nil { sound = NSSound(named: "Glass") }
        if let sound { sound.play() } else { NSSound.beep() }
    }

    private func stopPlayback() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        expiry?.invalidate()
        expiry = nil
        sound?.stop()
    }

    func stop() {
        queue.removeAll()
        stopPlayback()
    }
}
