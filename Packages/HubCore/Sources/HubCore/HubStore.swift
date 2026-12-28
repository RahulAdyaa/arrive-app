import Foundation

public struct ActivityRecord: Equatable, Sendable {
    public let activity: Activity
    public let receivedAt: TimeInterval
    public fileprivate(set) var isLost = false
}

public enum HubAlert: Equatable, Sendable {
    case succeeded(Activity)
    case failed(Activity)
    case allReady(Int)
    case groupIncomplete(WaitGroup, failedJob: Activity?)
}

public extension ActivityKey {
    // The slash is invalid in Activity v1. An external job can never claim
    // a local turn, even if their UUIDs happen to match.
    private static let turnSource = "arrive/agent"

    static func agentTurn(_ id: UUID) -> ActivityKey {
        ActivityKey(source: turnSource, id: id.uuidString.lowercased())
    }

    var isAgentTurn: Bool {
        source == Self.turnSource && UUID(uuidString: id)?.uuidString.lowercased() == id
    }
}

public struct WaitGroup: Equatable, Sendable {
    public let members: Set<ActivityKey>
    /// Turns live only in this group, outside the job and heartbeat tables.
    public let agentStates: [ActivityKey: ActivityState]
    public let readyCount: Int
    public let failedCount: Int
    public let cancelledCount: Int
    public let lostCount: Int
    public var hasFailure: Bool { failedCount > 0 }
    public var hasCancellation: Bool { cancelledCount > 0 }
    public var hasLost: Bool { lostCount > 0 }
    public var isSettled: Bool { readyCount + failedCount + cancelledCount + lostCount == members.count }
    public var isReady: Bool { readyCount == members.count }

    fileprivate init(_ keys: Set<ActivityKey>, records: [ActivityKey: ActivityRecord],
                     agentStates: [ActivityKey: ActivityState]) {
        members = keys
        self.agentStates = agentStates
        let states = keys.compactMap { agentStates[$0] ?? records[$0]?.activity.state }
        readyCount = states.filter { $0 == .succeeded }.count
        failedCount = states.filter { $0 == .failed }.count
        cancelledCount = states.filter { $0 == .cancelled }.count
        lostCount = keys.filter { records[$0]?.isLost == true }.count
    }
}

/// A single app session. Callers serialize mutations and supply an awake-time
/// clock in seconds. Wall-clock timestamps from producers never drive liveness.
public struct HubStore: Sendable {
    public static let lostAfter: TimeInterval = 30

    public private(set) var records: [ActivityKey: ActivityRecord] = [:]
    // v1 requires session-long replay protection. Isolate terminal identities
    // from the smaller set whose sequence still changes after a reconnect.
    private var retired: [ActivityKey: Date] = [:]
    private var hidden: [ActivityKey: (start: Date, seq: Int)] = [:]
    private var live: [ActivityKey: TimeInterval] = [:]
    public var hasLiveJobs: Bool { !live.isEmpty }
    public func hasLiveJobs(excluding source: String) -> Bool {
        live.keys.contains { $0.source != source }
    }
    private var reportedIncomplete = false
    public private(set) var group: WaitGroup?
    private var alerts: [HubAlert] = []

    public init() {}

    /// Recompute only on member transitions, so rendering or sorting rows
    /// never has to rescan the group.
    private mutating func refreshGroup(failure: Activity? = nil, agentStates: [ActivityKey: ActivityState]? = nil) {
        guard let current = group else { return }
        let next = WaitGroup(current.members, records: records, agentStates: agentStates ?? current.agentStates)
        group = next
        if next.isReady {
            // A previously lost job may yet succeed. Only a new, explicit
            // terminal snapshot can complete the group.
            alerts.append(.allReady(next.readyCount))
        } else if next.isSettled && !reportedIncomplete {
            reportedIncomplete = true
            // A failure that settles the group gets one combined notification.
            alerts.append(.groupIncomplete(next, failedJob: failure))
        } else if let failure {
            alerts.append(.failed(failure))
        }
    }

    @discardableResult
    public mutating func apply(_ activity: Activity, now: TimeInterval) throws -> Bool {
        try activity.validate()
        let key = activity.key
        if let start = retired[key] {
            guard start == activity.startedAt else { throw WireError.changedStart }
            return false
        }
        if let prior = hidden[key] {
            guard prior.start == activity.startedAt else { throw WireError.changedStart }
            guard activity.seq > prior.seq else { return false }
            // Dismissal never cancels a command. A reconnected hidden job can
            // hold the idle sleep assertion, but cannot create a row or alert.
            rememberDismissal(activity)
            live[key] = activity.state == .running ? now : nil
            return true
        }

        let previous = records[key]
        if let prior = previous?.activity {
            guard prior.startedAt == activity.startedAt else { throw WireError.changedStart }
            guard prior.state == .running, activity.seq > prior.seq else { return false }
        }
        records[key] = ActivityRecord(activity: activity, receivedAt: now)
        live[key] = activity.state == .running ? now : nil
        if group?.members.contains(key) == true {
            if activity.state != .running || previous?.isLost == true {
                refreshGroup(failure: activity.state == .failed ? activity : nil)
            }
        } else {
            switch activity.state {
            case .succeeded: alerts.append(.succeeded(activity))
            case .failed: alerts.append(.failed(activity))
            case .cancelled, .running: break
            }
        }
        return true
    }

    @discardableResult
    public mutating func tick(now: TimeInterval, local: Set<ActivityKey> = []) -> Bool {
        let count = live.count
        var groupChanged = false
        for (key, receivedAt) in live where now - receivedAt >= Self.lostAfter && !local.contains(key) {
            records[key]?.isLost = true
            live.removeValue(forKey: key)
            if group?.members.contains(key) == true { groupChanged = true }
        }
        if groupChanged { refreshGroup() }
        return count != live.count
    }

    @discardableResult
    public mutating func startGroup(_ keys: Set<ActivityKey>, agentTurns: Set<ActivityKey> = []) -> Bool {
        guard group == nil, keys.count + agentTurns.count >= 2,
              agentTurns.allSatisfy(\.isAgentTurn),
              keys.allSatisfy({ records[$0] != nil && live[$0] != nil }) else { return false }
        reportedIncomplete = false
        let states = Dictionary(uniqueKeysWithValues: agentTurns.map { ($0, ActivityState.running) })
        group = WaitGroup(keys.union(agentTurns), records: records, agentStates: states)
        return true
    }

    /// Record the first terminal outcome for each selected turn. A single
    /// tracker update can settle several turns and earns at most one alert.
    @discardableResult
    public mutating func settleAgentTurns(_ outcomes: [ActivityKey: ActivityState]) -> Bool {
        guard let current = group else { return false }
        var states = current.agentStates
        for (key, outcome) in outcomes where outcome != .running && states[key] == .running {
            states[key] = outcome
        }
        guard states != current.agentStates else { return false }
        refreshGroup(agentStates: states)
        return true
    }

    public mutating func dismissGroup() {
        group = nil
    }

    public mutating func dismiss(_ key: ActivityKey) {
        guard group?.members.contains(key) != true, let row = records.removeValue(forKey: key) else { return }
        rememberDismissal(row.activity)
    }

    private mutating func rememberDismissal(_ activity: Activity) {
        if activity.state == .running {
            hidden[activity.key] = (activity.startedAt, activity.seq)
        } else {
            hidden.removeValue(forKey: activity.key)
            retired[activity.key] = activity.startedAt
        }
    }

    public mutating func takeAlerts() -> [HubAlert] {
        defer { alerts.removeAll() }
        return alerts
    }
}
