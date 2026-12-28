import Foundation
import HubCore

enum FollowError: Error, Equatable {
    case keychain, denied, rateLimit, unavailable, invalidResponse, attemptChanged, delivery, publicTimeout
}

private struct Run: Decodable {
    let id: Int64
    let name: String?
    let runAttempt: Int
    let createdAt: Date
    let runStartedAt: Date?
    let status: String
    let conclusion: String?

    /// An incomplete completed response is neither success nor a heartbeat.
    func outcome() throws -> ActivityState? {
        switch status {
        case "queued", "requested", "pending", "waiting", "in_progress":
            guard conclusion == nil else { throw FollowError.invalidResponse }
            return .running
        case "completed":
            switch conclusion {
            case "success": return .succeeded
            case "failure", "timed_out", "startup_failure", "action_required": return .failed
            case "cancelled", "skipped", "neutral", "stale": return .cancelled
            case nil: return nil
            default: throw FollowError.invalidResponse
            }
        default:
            throw FollowError.invalidResponse
        }
    }
}

/// Each invocation follows one attempt. All HTTP, clock and socket effects
/// are supplied at the boundary so a recorded run can be replayed offline.
struct Follower {
    static let source = ActionsRun.source
    let target: RunTarget
    let get: (String?) async throws -> Page
    let publish: (Activity) throws -> Void
    var isPublic = false
    var clock: () -> WatchTime = WatchTime.current
    var now: () -> Date = Date.init
    var sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var onBackoff: (TimeInterval) -> Void = { _ in }

    func follow() async throws -> ActivityState {
        let schedule = PollSchedule(isPublic: isPublic, clock: clock, sleep: sleep)
        let identity = UUID().uuidString.lowercased()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        var first: Run?
        var etag: String?
        var title = "GitHub Actions"
        var seq = 0
        var retries = 0

        func backOff(_ error: FollowError, after seconds: TimeInterval? = nil) async throws {
            guard retries < 5 else { throw error }
            let delay = max(schedule.retryFloor, seconds ?? Double(2 << retries))
            retries += 1
            onBackoff(min(delay, schedule.remaining))
            try await schedule.wait(delay)
        }

        while true {
            try schedule.checkDeadline()
            let page: Page
            do {
                page = try await get(etag)
            } catch is URLError {
                try await backOff(.unavailable)
                continue
            }
            try schedule.checkDeadline()
            let confirmed = clock()
            let received = now()
            let state: ActivityState
            switch page.http.statusCode {
            case 200:
                guard let run = try? decoder.decode(Run.self, from: page.body),
                      run.id == target.id, run.runAttempt > 0 else { throw FollowError.invalidResponse }
                if let first {
                    guard run.runAttempt == first.runAttempt, run.createdAt == first.createdAt else {
                        throw FollowError.attemptChanged
                    }
                } else {
                    first = run
                }
                guard let outcome = try run.outcome() else {
                    etag = nil
                    try await backOff(.invalidResponse, after: page.rateDelay(at: received, failures: retries))
                    continue
                }
                state = outcome
                title = WorkflowTitle.make(repository: target.repository, name: run.name)
                etag = page.etag
            case 304:
                // Only a conditional request can affirm a previously live run.
                guard etag != nil, first != nil else { throw FollowError.invalidResponse }
                state = .running
            case 403, 429:
                guard let delay = try page.rateDelay(at: received, failures: retries) else {
                    throw FollowError.denied
                }
                try await backOff(.rateLimit, after: delay)
                continue
            case 408, 500...599:
                try await backOff(.unavailable, after: page.rateDelay(at: received, failures: retries))
                continue
            case 401, 404: throw FollowError.denied
            default: throw FollowError.invalidResponse
            }
            guard let first else { throw FollowError.invalidResponse }
            retries = 0
            func snapshot(at time: Date) -> Activity {
                seq += 1
                return Activity(source: Self.source, id: identity, seq: seq, title: title,
                                state: state, startedAt: first.runStartedAt ?? first.createdAt, updatedAt: time,
                                run: ActionsRun(repository: target.repository, id: target.id))
            }
            try await deliver(snapshot(at: received), schedule: schedule)
            if state != .running { return state }

            let limit = try page.rateDelay(at: received, failures: 0)
            if let limit { onBackoff(min(max(schedule.interval, limit), schedule.remaining)) }
            try await schedule.afterLiveResponse(at: confirmed, rateDelay: limit) {
                // A heartbeat is valid only on the live connection. The next
                // real GitHub response can reconnect and reconcile a missed beat.
                try publish(snapshot(at: now()))
            }
        }
    }

    private func deliver(_ frame: Activity, schedule: PollSchedule) async throws {
        for attempt in 0...2 {
            try schedule.checkDeadline()
            do {
                try publish(frame)
                return
            } catch {
                guard attempt < 2 else { throw FollowError.delivery }
                // Retry the identical frame, including a possibly lost final ack.
                try await schedule.wait(attempt == 0 ? 0.2 : 0.5)
            }
        }
    }
}
