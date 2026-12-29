import HubCore
import ArriveIPC
import SwiftUI

/// A queued message is a snapshot of the milestone. Never retain a captured
/// log in the queue. The action rechecks the capture when the user opens it.
struct NotchEvent: Equatable {
    enum Kind { case running, done, failed, group, ready, stopped, ring, agent, agentFinished, usage, find, update }

    let kind: Kind
    let title: String
    let subtitle: String
    let key: ActivityKey?
    let agentID: String?
    private let canOpenAgent: Bool
    private var canAnswer = false
    let provider: AgentProvider?
    let progress: Double?
    let segments: [Bool]
    let hasLog: Bool
    let failureCount: Int
    private let clockHeadline: String?
    private(set) var usageReset: Date?
    private(set) var weekly = false

    init(kind: Kind, title: String, subtitle: String, key: ActivityKey? = nil,
         progress: Double? = nil, segments: [Bool] = [], hasLog: Bool = false,
         failureCount: Int = 1, clockHeadline: String? = nil, agentID: String? = nil, provider: AgentProvider? = nil,
         canOpenAgent: Bool = true) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.key = key
        self.agentID = agentID
        self.canOpenAgent = canOpenAgent
        self.provider = provider
        self.progress = progress
        self.segments = segments
        self.hasLog = hasLog
        self.failureCount = failureCount
        self.clockHeadline = clockHeadline
    }

    init?(waiting: [AgentRow]) {
        guard let first = waiting.first(where: \.canAnswer) ?? waiting.first(where: \.canOpen) ?? waiting.first else { return nil }
        self.init(kind: .agent, title: waiting.count == 1 ? first.name : "\(waiting.count) agents need you",
                  subtitle: waiting.count == 1 ? first.caption(first.detail)
                    : (first.name.hasPrefix(first.provider.displayName) ? "" : first.provider.displayName + " · ") + first.detail + " · " + first.name,
                  agentID: first.id, provider: first.provider, canOpenAgent: first.canOpen)
        canAnswer = first.canAnswer
    }

    init(usage: UsageWindow, provider: AgentProvider, weekly: Bool) {
        let period = weekly ? "weekly" : "5-hour"
        let reset = weekly ? usage.resetsAt.formatted(.dateTime.weekday().hour().minute()) :
            usage.resetsAt.formatted(.dateTime.hour().minute())
        self.init(kind: .usage, title: "\(provider.displayName) · \(period) limit",
                  subtitle: "\(AgentUsageRow.percent(usage)) used · resets \(reset)", provider: provider)
        self.usageReset = usage.resetsAt
        self.weekly = weekly
    }

    init(finished row: AgentRow) {
        self.init(kind: .agentFinished, title: row.name, subtitle: row.caption("Finished"),
                  key: row.groupKey, agentID: row.id, provider: row.provider, canOpenAgent: row.canOpen)
    }

    /// Nobody has looked at these yet. Newest first.
    init?(unseen rows: [AgentRow]) {
        guard let row = rows.first(where: \.canOpen) ?? rows.first else { return nil }
        self.init(kind: .agentFinished, title: rows.count == 1 ? row.name : "\(rows.count) agents finished",
                  subtitle: rows.count == 1 ? row.caption(row.detail) : row.name,
                  key: row.groupKey, agentID: row.id, provider: row.provider, canOpenAgent: row.canOpen)
    }

    /// After a click that could only bring the app forward: which chat it was.
    init?(lookFor row: AgentRow) {
        guard let app = row.opensOnly, row.application != nil, row.title != nil || row.project != nil else { return nil }
        self.init(kind: .find, title: row.name, subtitle: "Choose this chat in \(app)", provider: row.provider)
    }

    /// A click opens the panel, where the button is.
    init(update version: AppVersion) {
        self.init(kind: .update, title: "Arrive \(version) is ready", subtitle: "Open Arrive to update")
    }

    init(ring: ClockRing) {
        self.init(kind: .ring, title: ring.title,
                  subtitle: ring.subtitle ?? (ring.key.clockSymbol == "alarm" ? "Alarm" : "Timer"),
                  key: ring.key, clockHeadline: ring.headline)
    }

    @MainActor init(running job: Activity, progress: Double?, model: HubModel, now: Date = .now) {
        let subtitle: String
        let size = job.download?.size
        if let detail = job.downloadDetail {
            subtitle = detail
        } else if let eta = job.eta, eta > now {
            let seconds = eta.timeIntervalSince(now)
            let remaining = seconds < 60 ? "\(Int(ceil(seconds))) sec" :
                (seconds < 3600 ? "\(Int((seconds / 60).rounded())) min" : duration(seconds))
            subtitle = size.map { "\($0) · about \(remaining) left" } ?? "About \(remaining) left"
        } else if let size {
            subtitle = size
        } else {
            subtitle = "Running for \(duration(now.timeIntervalSince(job.startedAt)))"
        }
        self.init(kind: .running, title: model.displayName(job), subtitle: subtitle,
                  key: job.key, progress: progress)
    }

    @MainActor init(_ alert: HubAlert, model: HubModel) {
        switch alert {
        case .succeeded(let job):
            self.init(kind: .done, title: model.displayName(job),
                      subtitle: "Finished in \(duration(job.effectiveEnd.timeIntervalSince(job.startedAt)))",
                      key: job.key)
        case .failed(let job):
            let captured = job.key.terminalSource == .run && ErrorTail.isAvailable(id: job.id, paths: model.paths)
            self.init(kind: .failed, title: model.displayName(job),
                      subtitle: "Failed after \(duration(job.effectiveEnd.timeIntervalSince(job.startedAt)))",
                      key: job.key, hasLog: captured)
        case .allReady(let count):
            self.init(kind: .ready, title: count == 2 ? "Both ready" : "All \(count) ready",
                      subtitle: model.store.group?.agentStates.isEmpty == false
                    ? "Everything has finished" : "All jobs finished successfully",
                  segments: Array(repeating: true, count: count))
        case .groupIncomplete(let group, _):
            self.init(group: group, model: model)
        }
    }

    @MainActor init(group: WaitGroup, model: HubModel) {
        let members = model.visible.filter { group.members.contains($0.activity.key) }
        let ready = members.filter { $0.activity.state == .succeeded }
        let pending = members.filter { $0.activity.state != .succeeded }
        let subtitle: String
        if group.agentStates.isEmpty && members.count == 2 {
            subtitle = (ready + pending).map {
                "\(model.displayName($0.activity)) \(JobStatus($0).label.lowercased())"
            }.joined(separator: " · ")
        } else {
            var parts = ["\(group.readyCount) ready"]
            let waiting = model.agents.waiting.filter { group.agentStates[$0.groupKey] == .running }.count
            let running = pending.filter { JobStatus($0) == .running }.count +
                group.agentStates.values.filter { $0 == .running }.count - waiting
            if waiting > 0 { parts.append("\(waiting) waiting") }
            if running > 0 { parts.append("\(running) running") }
            if group.hasFailure { parts.append("\(group.failedCount) failed") }
            if group.hasCancellation { parts.append("\(group.cancelledCount) cancelled") }
            if group.hasLost { parts.append("\(group.lostCount) lost") }
            subtitle = parts.joined(separator: " · ")
        }
        self.init(kind: group.isSettled ? .stopped : .group,
                  title: group.isSettled ? group.headline : "Wait for all",
                  subtitle: subtitle, segments: (0..<group.members.count).map { $0 < group.readyCount })
    }

    var text: String {
        switch kind {
        case .running: return progress.map { "\(Int(($0 * 100).rounded()))%" } ?? "Live"
        case .done: return "Done"
        case .failed: return "Failed"
        case .group, .stopped: return "\(segments.filter { $0 }.count) of \(segments.count)"
        case .ready: return "Ready"
        case .agent: return "Needs you"
        case .agentFinished: return "Done"
        case .usage: return "Limit"
        case .find: return "Find it"
        case .update: return "New"
        case .ring: return clockHeadline ?? "Done"
        }
    }

    var symbol: String {
        switch kind {
        case .running: return progress == nil ? "arrow.down" : "circle"
        case .group: return "hourglass"
        case .done, .ready, .agentFinished: return "checkmark"
        case .agent: return "exclamationmark"
        case .usage: return "gauge.with.dots.needle.67percent"
        case .find: return "magnifyingglass"
        case .update: return "arrow.down"
        case .failed: return "xmark"
        case .stopped: return "exclamationmark"
        case .ring: return key?.clockSymbol ?? "timer"
        }
    }

    var color: Color {
        switch kind {
        case .running, .find, .update: return .blue
        case .agent, .usage: return AgentBadge.amber
        case .agentFinished: return .green
        case .group, .ring: return .orange
        case .done, .ready: return .green
        case .failed, .stopped: return .red
        }
    }

    var pill: String? {
        switch kind {
        case .done: return "Show"
        case .failed where hasLog: return "View Log"
        case .agent, .agentFinished: return canAnswer ? "Answer" : canOpenAgent ? "Open" : nil
        case .ring: return "Stop"
        default: return nil
        }
    }

    var important: Bool {
        switch kind {
        case .running, .done, .group, .agentFinished, .usage, .update: return false
        // The answer to a click, so also over a full-screen app.
        case .failed, .ready, .stopped, .ring, .agent, .find: return true
        }
    }

    var hold: TimeInterval? {
        switch kind {
        case .running, .group, .usage: return 2
        case .done: return 2.5
        case .agent, .find: return 5
        case .agentFinished, .update: return 3
        case .failed, .ready, .stopped: return 4
        case .ring: return nil // The sound queue owns this deadline, even with Reduce Motion.
        }
    }
}
