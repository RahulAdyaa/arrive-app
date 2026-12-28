import Foundation
import ArriveIPC

/// The running interval spans sleep and relaunch. Only a user action writes
/// the accumulated time, and only a visible view samples the current value.
struct StopwatchState: Codable, Equatable {
    private var accumulated: TimeInterval = 0
    private var started: Date?

    init(at now: Date) { started = now }
    var isRunning: Bool { started != nil }

    func elapsed(at now: Date) -> TimeInterval {
        accumulated + (started.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    mutating func toggle(at now: Date) {
        if isRunning {
            accumulated = elapsed(at: now)
            started = nil
        } else {
            started = now
        }
    }

    static func load(from file: PrivateStateFile) throws -> Self? {
        guard let data = try file.read(limit: 1024) else { return nil }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.accumulated.isFinite, value.accumulated >= 0,
              value.started.map({ $0 > .distantPast && $0 < .distantFuture }) ?? true else {
            throw HubError.unsafeFile
        }
        return value
    }
}
