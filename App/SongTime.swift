import Foundation

/// Where a song is, from the player's last reading. It runs on a clock that
/// changing the Mac's time can't move.
struct SongTime: Equatable, Sendable {
    let length: TimeInterval
    /// Zero while paused.
    let speed: Double
    private let start: TimeInterval
    private let moment: ContinuousClock.Instant
    // As the player sent them: the position, and when it was read.
    private let reading: [Double?]

    private static func number(_ raw: Any?) -> Double? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    /// `last` is the reading before this one, possibly the very same.
    init?(_ raw: [String: Any], playing: Bool, after last: SongTime? = nil,
          wall: Date = .now, now: ContinuousClock.Instant = .now) {
        guard let micros = Self.number(raw["durationMicros"]), micros > 0, micros <= 86_400_000_000,
              let elapsed = Self.number(raw["elapsedTimeMicros"]) else { return nil }
        length = micros / 1e6
        let stamp = Self.number(raw["timestampEpochMicros"])
        reading = [elapsed, stamp]
        let rate = Self.number(raw["playbackRate"]) ?? 1
        speed = playing ? (abs(rate) <= 100 ? rate : 1) : 0
        if let last, last.reading == reading, last.length == length {
            // It may pause, resume or change speed without saying where.
            let steady = last.speed == speed
            start = steady ? last.start : last.position(at: now)
            moment = steady ? last.moment : now
        } else {
            start = elapsed / 1e6
            let age = stamp.map { wall.timeIntervalSince1970 - $0 / 1e6 } ?? 0
            moment = now - .seconds(min(max(age, 0), 86_400))
        }
    }

    func position(at now: ContinuousClock.Instant) -> TimeInterval {
        min(max(start + speed * (moment.duration(to: now) / .seconds(1)), 0), length)
    }

    func played(at now: ContinuousClock.Instant) -> String { Self.label(Int(position(at: now))) }
    func left(at now: ContinuousClock.Instant) -> String { "−" + Self.label(Int(length) - Int(position(at: now))) }

    private static func label(_ seconds: Int) -> String {
        let rest = String(format: "%02d", seconds % 60)
        guard seconds >= 3600 else { return "\(seconds / 60):\(rest)" }
        return "\(seconds / 3600):" + String(format: "%02d", seconds / 60 % 60) + ":" + rest
    }

    /// Just after the next full second of the song, at most about twice a second.
    func nextSecond(after now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        let current = position(at: now).rounded(.down)
        guard speed > 0, current < length.rounded(.down) else { return nil }
        let next = current + max(1, (speed / 2).rounded(.up))
        return moment + .seconds((next - start) / speed + 0.015)
    }

    func agrees(with other: Self, at now: ContinuousClock.Instant) -> Bool {
        Int(length) == Int(other.length) && speed == other.speed &&
            abs(position(at: now) - other.position(at: now)) < 1
    }

    /// The same reading again, possibly under a fresh moment. After a gap
    /// only its own moment tells it from a new one at the same position.
    func repeats(_ other: Self, gap: Bool) -> Bool {
        guard reading[0] == other.reading[0] else { return false }
        return (reading[1] != nil && reading[1] == other.reading[1]) || (!gap && runs(like: other))
    }

    func runs(like other: Self) -> Bool { length == other.length && speed == other.speed }

    var isFromZero: Bool { reading[0] == 0 }
}

/// The time that counts for the current item. When a title, artist, album or
/// cover arrives, browsers repeat the last position under a fresh moment. It
/// may belong to the song before, or be long out of date for this one.
struct SongClock {
    private(set) var time: SongTime?
    /// When to call `settle` if nothing new comes before.
    private(set) var due: ContinuousClock.Instant?
    /// How long a repeated position under a new title waits for a new one.
    var wait: Duration = .seconds(2)
    private var item: NowPlayingItem?
    private var since = ContinuousClock.now
    private var last: SongTime?
    /// The clock that last ran for this player, also under an earlier title.
    private var ran: SongTime?
    /// `last` came under an earlier title.
    private var borrowed = false
    /// No player or no time since `last`.
    private var gap = false

    mutating func read(_ next: NowPlayingItem?, now: ContinuousClock.Instant = .now) {
        due = nil
        if let time { ran = time }
        guard let next else { time = nil; gap = true; return }
        if item?.pid != next.pid || item?.bundleID != next.bundleID {
            self = SongClock(wait: wait, since: now)
        } else if item?.sameItem(as: next) != true {
            time = nil
            since = now
            borrowed = last != nil
        }
        item = next
        guard let reading = next.time else { time = nil; gap = true; return }
        let repeated = last.map { reading.repeats($0, gap: gap) } == true
        last = reading
        gap = false
        if !repeated {
            borrowed = false
            if time?.agrees(with: reading, at: now) != true { time = reading }
        } else if borrowed {
            // A pause or another length without a new position: nothing says
            // where this title is.
            if ran?.runs(like: reading) != true { ran = nil }
            settle(now)
        } else if let time {
            // Within three seconds it is a late cover. After that players
            // really do start the same song again.
            let late = time.runs(like: reading) && since.duration(to: now) < .seconds(3)
            if !late, !time.agrees(with: reading, at: now) { self.time = reading }
        } else {
            // The same song is back after a moment without it.
            time = ran.flatMap { $0.runs(like: reading) ? $0 : nil } ?? reading
        }
    }

    /// Whether the time runs on under the new title, if only a repeated
    /// position came with it.
    mutating func settle(_ now: ContinuousClock.Instant = .now) {
        due = nil
        guard borrowed, let ran, let last else { return }
        let position = ran.position(at: now)
        // Below three seconds a wrong guess hardly shows.
        if position >= 3 {
            // Paused: only the player knows whether this is another song.
            if ran.speed == 0 { return }
            let end = since + wait
            if now < end { due = end; return }
        }
        // The song before was over, so zero is the start of this one.
        if position < ran.length { time = ran } else if last.isFromZero { time = last } else { return }
        borrowed = false
    }
}

extension SongClock {
    init(wait: Duration, since: ContinuousClock.Instant = .now) {
        self.wait = wait
        self.since = since
    }
}
