import Darwin
import Foundation

/// Monotonic time drives deadlines. Comparing it with awake time detects
/// sleep between polls without treating a wall-clock correction as a wake.
struct WatchTime {
    let continuous: TimeInterval
    let awake: TimeInterval

    static func current() -> WatchTime {
        WatchTime(continuous: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9,
                  awake: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9)
    }
}

struct PollSchedule {
    private let isPublic: Bool
    private let clock: () -> WatchTime
    private let sleep: (TimeInterval) async throws -> Void
    private let deadline: TimeInterval

    init(isPublic: Bool, clock: @escaping () -> WatchTime,
         sleep: @escaping (TimeInterval) async throws -> Void) {
        self.isPublic = isPublic
        self.clock = clock
        self.sleep = sleep
        deadline = isPublic ? clock().continuous + 2 * 3600 : .infinity
    }

    var interval: TimeInterval { isPublic ? 75 : 5 }
    var retryFloor: TimeInterval { isPublic ? interval : 0 }
    var remaining: TimeInterval { max(0, deadline - clock().continuous) }

    func checkDeadline() throws {
        try Task.checkCancellation()
        guard remaining > 0 else { throw FollowError.publicTimeout }
    }

    func wait(_ seconds: TimeInterval) async throws {
        try checkDeadline()
        if seconds > 0 { try await sleep(min(seconds, remaining)) }
        try checkDeadline()
    }

    /// Only a live 200 or a conditional 304 opens a heartbeat window.
    /// Count from the response so local socket latency does not shift the poll.
    func afterLiveResponse(at start: WatchTime, rateDelay: TimeInterval?,
                           heartbeat: () throws -> Void) async throws {
        let delay = max(interval, rateDelay ?? 0)
        guard isPublic else {
            try await wait(delay)
            return
        }
        for offset in stride(from: 10.0, to: interval, by: 10) {
            let due = start.continuous + offset
            try await wait(due - clock().continuous)
            let current = clock()
            let suspended = (current.continuous - start.continuous) - (current.awake - start.awake)
            // After a wake, stalled process or lost socket, wait for fresh
            // GitHub evidence. Never replay old beats in a burst.
            guard suspended < 0.5, current.continuous - due < 5 else { break }
            do { try heartbeat() }
            catch is CancellationError { throw CancellationError() }
            catch { break }
        }
        // An extended GitHub rate-limit wait must not keep a stale job alive.
        try await wait(start.continuous + delay - clock().continuous)
    }
}
