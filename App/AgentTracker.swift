import ArriveIPC
import Foundation
import HubCore

enum AgentState: String, Sendable {
    case working, waiting, finished, failed, stopped
    /// Working or asking when last heard of, by an agent that doesn't say when
    /// somebody stops it. It may still go on, so it isn't over either.
    case quiet
}

struct AgentRow: Equatable, Identifiable, Sendable {
    let id: String
    let provider: AgentProvider
    let session: String
    let project: String?
    var title: String?
    let detail: String
    let state: AgentState
    let since: Date
    let owner: Int32
    let application: String?
    let tty: String?
    var elapsed: TimeInterval? = nil
    var applicationPID: Int32? = nil
    var conversation: String? = nil
    var groupKey: ActivityKey = .agentTurn(UUID())
    /// Its request is on a card in the panel.
    var canAnswer = false
    /// The detail already says how long ago somebody was asked.
    var saysWhen = false
    /// From the agent's own list. Arrive never guesses how far one is.
    var steps: AgentSteps? = nil
    var isActive: Bool { state == .working || state == .waiting || state == .quiet }
    var canOpen: Bool { (applicationPID ?? 0) > 1 || application != nil }

    /// The one name for the panel, hover, alerts, group labels and VoiceOver:
    /// the task, else its folder, else "Claude chat".
    var name: String { title ?? project ?? provider.displayName + " chat" }
    var spokenName: String { title == nil && project == nil ? name : provider.displayName + ", " + name }
    /// The second line everywhere: which agent, what it does, and where. The
    /// agent is left out where the first line already names it.
    func caption(_ text: String) -> String {
        title == nil && project == nil ? text : provider.displayName + " · " + status(text)
    }
    /// Adds the folder unless it is already the name.
    func status(_ text: String, separator: String = " · ") -> String {
        guard title != nil, let project else { return text }
        return text + separator + project
    }
}

/// When to call again for something that was missed, in seconds after it.
enum Reminder {
    static let waiting: [TimeInterval] = [300, 900, 1_800, 3_600]
    static let finished: [TimeInterval] = [300, 1_800]

    static func first(_ times: [TimeInterval], from start: Date) -> Date? { times.first.map(start.addingTimeInterval) }

    /// Never sooner than five minutes after the last one, which can be late
    /// when nobody was there.
    static func next(_ times: [TimeInterval], from start: Date, at now: Date) -> Date? {
        times.first { $0 >= now.timeIntervalSince(start) + 299 }.map(start.addingTimeInterval)
    }
}

@MainActor
final class AgentTracker {
    var onChange: (() -> Void)?
    /// After every look at the waits, even when no row changed.
    var onTick: (() -> Void)?
    var onAttention: (([AgentRow], Bool) -> Void)?
    var onFinished: ((AgentRow) -> Void)?
    /// Finished a while ago, and nobody has looked yet. Newest first.
    var onUnseen: (([AgentRow]) -> Void)?
    /// Whether to call again for what was missed.
    private(set) var reminds = true
    var isGrouped: (ActivityKey) -> Bool = { _ in false }
    /// Whether the app with this agent is in front.
    var isInFront: (AgentRow) -> Bool = { _ in false }
    /// When somebody last touched the mouse or the keyboard, not what they did.
    var lastInput: () -> Date = { .distantPast }
    private(set) var rows: [AgentRow] = []

    /// A Codex permission can lack a call ID. Keep it associated with the
    /// tool, never whichever concurrent invocation happened to arrive last.
    private struct WaitKey: Hashable {
        let scope: String
        let request: String?
        let tool: String?

        init(_ event: AgentPacket) {
            scope = event.helper ?? ""
            request = event.provider == .claude ? nil : event.request
            tool = event.provider != .claude && request == nil ? event.tool : nil
        }
    }

    /// A candidate belongs to a particular helper (empty for the main turn).
    /// Object identity also invalidates late listing results across turns.
    private final class Wait {
        let request: String?
        let tool: String?
        let since: Date
        /// Says that somebody is needed, but not for which call.
        let isNotice: Bool
        var reason: String
        var confirmed = false
        var listedBusy = false
        /// Claude's own list said last that this still waits.
        var listed = false
        var opened = false
        var seenInFront: Date?
        /// The latest request, if the agent can't tell several apart.
        var askedAt: Date
        /// When somebody using the Mac was first seen in the agent's app after
        /// that. Escape can only be pressed there.
        var visited: Date?
        /// That app was in front already when the request came.
        var wasInFront = false
        /// Codex was known and not in front when it asked.
        var alone = false
        // A different Claude tool may have run beside this wait. Only a
        // listing started after that event can settle the ambiguity.
        var parallelCheck: UUID?
        var needsAttention: Bool { confirmed && !opened }
        var asked: String {
            switch reason {
            case "Has a question": "Asked a question"
            case "Needs sign-in": "Asked you to sign in"
            default: "Asked for approval"
            }
        }
        var notified = false
        /// When to call again if it still waits then.
        var remindAt: Date?
        var baseline: Set<Int32>?
        var prior: Set<Int32> = []
        var priorAt = Date.distantPast

        init(_ e: AgentPacket, reason: String) {
            request = e.request
            tool = e.tool
            since = e.at
            askedAt = e.at
            remindAt = Reminder.first(Reminder.waiting, from: e.at)
            isNotice = e.event == "Notification"
            self.reason = reason
        }

        func repeats(_ event: AgentPacket) -> Bool {
            if event.provider == .codex, event.event == "PermissionRequest", event.request == nil {
                // Real Codex permission hooks omit call IDs. A prior server
                // may still be running when a second command needs approval.
                return !opened && event.at.timeIntervalSince(since) <= 1
            }
            return event.request == nil || request == nil || request == event.request
        }
    }

    private struct Call {
        let tool: String
        let command: String?
        let at: Date
    }

    private final class Session {
        let groupKey: ActivityKey
        let id: String
        let provider: AgentProvider
        let session: String
        var project: String?
        var title: String?
        var owner: Int32
        var birth: UInt64?
        var application: String?
        var applicationPID: Int32?
        var conversation: String?
        var tty: String?
        var start: Date
        var last: Date
        var turn: String?
        var retiredTurns: [String] = []
        // Each parent or helper owns its own call IDs. Empty string
        // represents a tool whose name isn't on the wire allowlist.
        var inFlight: [String: [String: Call]] = [:]
        var answered: [String] = []
        var lastAnswer: [String: [String: Date]] = [:]
        var work = "Working"
        var helpers: Set<String> = []
        var tasks: [String: Bool] = [:]
        var list: AgentSteps?
        var waits: [WaitKey: Wait] = [:]
        var ended: AgentState?
        var stoppedAt: Date?
        var nextCheck = Date.distantPast
        /// A request that nobody was there to answer has just ended.
        var endedAlone = false
        /// Finished after more than a minute, and nobody has looked at its app.
        var unseen = false
        var remindAt: Date?

        init(_ e: AgentPacket, id: String, birth: UInt64?, groupKey: ActivityKey) {
            self.groupKey = groupKey
            self.id = id
            provider = e.provider
            session = e.session
            project = e.project
            owner = e.owner
            self.birth = birth
            application = e.application
            applicationPID = e.applicationPID
            conversation = e.conversation
            tty = e.tty
            start = e.at
            last = e.at
        }

        func end(_ state: AgentState, at: Date) {
            waits.removeAll()
            ended = state
            if state != .finished { helpers.removeAll() }
            if helpers.isEmpty { stoppedAt = at }
        }

        func checkParallelTool(_ wait: Wait) {
            wait.parallelCheck = UUID()
            nextCheck = .distantPast
        }

        func reconcile(_ e: AgentPacket, scope: String) -> Bool {
            let key = e.request.map { scope + ":" + $0 }
            if let key, answered.contains(key) { return false }
            let tool = e.tool ?? ""
            switch e.event {
            case "PreToolUse":
                if let id = e.request { inFlight[scope, default: [:]][id] = Call(tool: tool, command: e.command, at: e.at) }
                if provider == .claude, let wait = waits[WaitKey(e)] {
                    if wait.tool != e.tool { checkParallelTool(wait) }
                    else if wait.repeats(e) { return false }
                }
            case "PermissionRequest":
                if provider == .codex, e.request == nil, inFlight[scope]?.values.contains(where: { $0.tool == tool }) != true,
                   let previous = lastAnswer[scope]?[tool], e.at.timeIntervalSince(previous) < 0.3 {
                    return false
                }
            case "PermissionDenied", "PostToolUse", "PostToolUseFailure":
                // Kimi says here that a request was answered, before the tool runs.
                if let key, e.event != "PermissionDenied" || provider != .kimi {
                    if answered.count >= 128 { answered.removeFirst() }
                    answered.append(key)
                }
                let started = e.request.flatMap { inFlight[scope]?.removeValue(forKey: $0) }
                let closedTool = started.flatMap { $0.tool.isEmpty ? nil : $0.tool } ?? tool
                lastAnswer[scope, default: [:]][closedTool] = e.at
                for (pending, wait) in waits where pending.scope == scope {
                    let sameTool = (wait.tool ?? "") == closedTool
                    if let request = wait.request, let finished = e.request {
                        if request == finished { waits[pending] = nil }
                        else if provider == .claude, !sameTool { checkParallelTool(wait) }
                    } else if provider == .claude {
                        if sameTool { waits[pending] = nil }
                        else { checkParallelTool(wait) }
                    } else if wait.isNotice {
                        // Calls without a number can't be told apart. The next
                        // result then means that the agent goes on.
                        if inFlight[scope]?.isEmpty != false { waits[pending] = nil }
                    } else if sameTool, inFlight[scope]?.values.contains(where: { $0.tool == closedTool }) != true {
                        endedAlone = endedAlone || e.event == "PostToolUse" && wait.alone && wait.seenInFront == nil
                        waits[pending] = nil
                    }
                }
            default: break
            }
            return true
        }

        var knowsApp: Bool { (applicationPID ?? 0) > 1 || application != nil }

        /// Escape at a request looks the same as nobody being there. Two
        /// minutes without news after a visit, it has probably been answered.
        /// Without a known app nobody can tell, so give it fifteen.
        func mayBeGone(_ wait: Wait, at now: Date) -> Bool {
            guard provider.info.quietLimit != nil, let seen = knowsApp ? wait.visited : wait.askedAt else { return false }
            return now.timeIntervalSince(max(seen, last)) >= (knowsApp ? 120 : 900)
        }

        /// Nothing came for so long that a turn nobody ended must be over. Not
        /// while a request still waits for somebody.
        func isOver(at now: Date) -> Bool {
            guard let limit = provider.info.quietLimit,
                  !waits.values.contains(where: { !$0.opened && !mayBeGone($0, at: now) }) else { return false }
            return now.timeIntervalSince(waits.values.compactMap(\.visited).reduce(last, max)) >= limit
        }

        /// Somebody typing or clicking in the agent's app sees the request. If
        /// it was in front already, they may just be leaving.
        func look(inFront: Bool, lastInput: Date, at now: Date) {
            for wait in waits.values where wait.visited == nil {
                if !inFront { wait.wasInFront = false }
                else if lastInput > wait.askedAt.addingTimeInterval(wait.wasInFront ? 3 : 0) { wait.visited = now }
            }
        }

        var steps: AgentSteps? {
            let steps = tasks.isEmpty ? list : AgentSteps(done: tasks.values.filter { $0 }.count, total: tasks.count)
            return steps?.total == 0 ? nil : steps
        }

        /// It may wait for an approval that the agent doesn't report, or just
        /// take long. Nobody can tell, so this says only what is known. Any
        /// later news means that the agent went on, whatever became of it.
        func unfinished(at now: Date) -> String? {
            let calls = inFlight.values.flatMap(\.values).filter {
                AgentTracker.isCommand($0.tool) && now.timeIntervalSince($0.at) >= 60 && last.timeIntervalSince($0.at) < 1
            }
            return calls.min { $0.at < $1.at }.map { call in
                "Command not finished" + (call.command.map { ": " + $0 } ?? "")
            }
        }

        func row(at now: Date) -> AgentRow {
            let open = waits.values.filter(\.needsAttention)
            let calling = open.filter { !mayBeGone($0, at: now) }
            let wait = (calling.isEmpty ? open : calling).min { $0.since < $1.since }
            let quiet = Int(now.timeIntervalSince(last) / 60), hasLimit = provider.info.quietLimit != nil
            let unsure = hasLimit && stoppedAt == nil && (wait == nil ? quiet >= 5 : calling.isEmpty)
            let asked = wait.flatMap { wait -> String? in
                let minutes = Int(now.timeIntervalSince(wait.askedAt) / 60)
                return hasLimit && minutes >= 2 ? wait.asked + " \(minutes) min ago" : nil
            }
            let state: AgentState = unsure ? .quiet : wait != nil ? .waiting : (stoppedAt != nil ? ended ?? .stopped : .working)
            let detail: String
            switch state {
            case .waiting: detail = asked ?? wait?.reason ?? "Needs you"
            case .working:
                var parts = [helpers.isEmpty || ended == nil ? unfinished(at: now) ?? work : "Working"]
                if let steps { parts.append("\(steps.done) of \(steps.total) steps") }
                if !helpers.isEmpty { parts.append("\(helpers.count) helper" + (helpers.count == 1 ? "" : "s")) }
                detail = parts.joined(separator: " · ")
            case .finished:
                let minutes = Int(now.timeIntervalSince(stoppedAt ?? now) / 60)
                detail = minutes >= 2 ? "Finished \(minutes) min ago" : "Finished"
            case .failed: detail = "Failed"
            case .stopped: detail = "Stopped"
            case .quiet: detail = asked ?? "No news for \(quiet) min"
            }
            let text = quiet >= 10 && stoppedAt == nil && birth != nil && state != .quiet && asked == nil
                ? detail + " · Quiet for \(quiet) min" : detail
            return AgentRow(id: id, provider: provider, session: session, project: project, title: title,
                            detail: text, state: state, since: wait?.since ?? start,
                            owner: owner, application: application, tty: tty,
                            elapsed: (stoppedAt ?? (state == .quiet ? last : nil)).map { max(0, $0.timeIntervalSince(start)) }, applicationPID: applicationPID,
                            conversation: conversation, groupKey: groupKey, saysWhen: asked != nil,
                            steps: state == .working || state == .waiting ? steps : nil)
        }
    }

    private var sessions: [String: Session] = [:]
    /// The latest turn of each chat that Codex's app asked for itself. What
    /// follows in it says nothing about that, not even its end.
    private var ownTurns: [String: String] = [:]
    /// Codex chats that answer their own requests ("Approve for me"). Codex
    /// tells hooks about a request before it decides who answers, and never
    /// who does. If one ends while nobody was in Codex, it was Codex. Then the
    /// next gets time for that: of 1,587 such reviews on the first Mac, none
    /// took longer than 37 seconds. A longer one calls after all.
    private var answersItself: Set<String> = []
    private static let review: TimeInterval = 45
    private var timer: Task<Void, Never>?
    private var lookup: UUID?
    private var nextOwnerCheck = Date.distantPast
    private var nextList = Date.distantPast
    private var sleeping = false
    private var alertAt: Date?
    private var remindedAt: Date?
    private let automatic: Bool
    private let now: () -> Date
    private let birth: (Int32) -> UInt64?
    private let children: (Int32) -> Set<Int32>?
    typealias Listing = ([AgentMonitor.Owner], @escaping @MainActor ([String: ClaudeStatus]?) -> Void) -> Void
    private let list: Listing

    init(automatic: Bool = true, now: @escaping () -> Date = { .now },
         birth: @escaping (Int32) -> UInt64? = AgentMonitor.birth,
         children: @escaping (Int32) -> Set<Int32>? = AgentMonitor.children,
         list: @escaping Listing = { owners, reply in
             Task {
                 let entries = await Task.detached(priority: .utility) { ClaudeStatus.list(owners: owners) }.value
                 reply(entries)
             }
         }) {
        self.automatic = automatic
        self.now = now
        self.birth = birth
        self.children = children
        self.list = list
    }

    /// A visit may end before the next hook arrives. Remember only the
    /// first visit for each live unnamed wait, never an app history.
    func hostLeftForeground(matching matches: (AgentRow) -> Bool) {
        let time = now()
        for s in sessions.values where s.unseen && matches(s.row(at: time)) { see(s, lastInput: lastInput()) }
        for s in sessions.values where !s.waits.isEmpty && matches(s.row(at: time)) {
            s.look(inFront: true, lastInput: lastInput(), at: time)
            s.look(inFront: false, lastInput: lastInput(), at: time)
        }
        for s in sessions.values where s.provider == .codex && s.waits.values.contains(where: { $0.request == nil }) {
            guard matches(s.row(at: time)) else { continue }
            for wait in s.waits.values where wait.request == nil && wait.seenInFront == nil && wait.since <= time {
                wait.seenInFront = time
            }
        }
    }

    func receive(_ e: AgentPacket, isFrontmost: (AgentRow) -> Bool = { _ in false }) {
        let id = e.provider.rawValue + ":" + e.session
        let scope = e.helper ?? ""
        let parent = scope.isEmpty
        if e.own == true {
            if ownTurns.count >= 256 { ownTurns.removeAll() }
            ownTurns[id] = e.turn ?? ""
            return
        }
        // Without a turn it can only be told apart where there is no task.
        if let own = ownTurns[id], e.event != "UserPromptSubmit",
           e.turn.map({ $0 == own }) ?? (sessions[id] == nil) { return }
        let reason = waitReason(e)
        guard e.event != "SessionStart", e.event != "Notification" || reason != nil ||
              e.reason == "idle_prompt" || e.reason == "auth_success"
        else { return }
        let previous = sessions[id]
        let prompt = parent && e.event == "UserPromptSubmit"
        let sameTurn = parent && e.turn != nil && previous?.turn == e.turn
        if let previous, e.at < previous.last {
            // Separate async hook processes can reach the socket in reverse
            // timestamp order. Only reconcile the same live turn.
            guard sameTurn, e.provider != .claude, previous.stoppedAt == nil,
                  previous.last.timeIntervalSince(e.at) <= 0.2,
                  prompt || ["PermissionRequest", "PreToolUse", "PostToolUse"].contains(e.event),
                  prompt || e.request != nil ||
                      previous.lastAnswer[scope]?[e.tool ?? ""].map({ $0 < e.at }) != false else { return }
        }
        let latePrompt = prompt && sameTurn
        let earlyTool = parent && !sameTurn && e.turn != nil && previous?.stoppedAt != nil &&
            (e.event == "PreToolUse" || e.event == "PermissionRequest")
        // Some agents only say that they called the model again. After an end
        // that is new work, otherwise a sign of life.
        let resumed = parent && e.event == "Working" && previous?.ended != nil
        let newTurn = (prompt && !latePrompt) || earlyTool || resumed
        if parent, let turn = e.turn, previous?.retiredTurns.contains(turn) == true { return }
        let ownerBirth = e.owner > 1 ? birth(e.owner) : nil
        if let previous, !newTurn {
            if let current = previous.turn, let turn = e.turn, current != turn, parent { return }
            if parent && e.owner > 1 && previous.owner > 1 && previous.owner != e.owner { return }
            // A one-shot client may exit milliseconds after Stop. SessionEnd
            // is cleanup and must not overwrite its outcome during warmup.
            if previous.stoppedAt != nil { return }
        }
        if previous == nil {
            guard prompt || !e.provider.info.startsWithPrompt else { return }
            guard !["SessionEnd", "Interrupt", "SubagentStop"].contains(e.event), e.reason != "auth_success" else { return }
            if sessions.count >= 64, let oldest = sessions.values.filter({ $0.waits.isEmpty }).min(by: { $0.last < $1.last }) {
                sessions[oldest.id] = nil
            }
            guard sessions.count < 64 else { return }
        }
        let s: Session
        if let previous, !newTurn {
            s = previous
        } else {
            // A follow-up can steer work that's still in the wait group.
            // Carry only its membership across, never old tool calls or waits.
            // Unselected turns need a fresh key to invalidate stale hover actions.
            let key: ActivityKey
            if prompt, let previous, previous.stoppedAt == nil, isGrouped(previous.groupKey) {
                key = previous.groupKey
            } else {
                key = .agentTurn(UUID())
            }
            s = Session(e, id: id, birth: ownerBirth, groupKey: key)
            s.title = previous?.title
            s.retiredTurns = previous?.retiredTurns ?? []
            if let turn = previous?.turn {
                s.retiredTurns = Array(s.retiredTurns.suffix(15)) + [turn]
            }
            sessions[id] = s
        }
        guard s.reconcile(e, scope: scope) else { return }
        if s.endedAlone {
            s.endedAlone = false
            if !isInFront(s.row(at: e.at)) {
                if answersItself.count >= 256 { answersItself.removeAll() }
                answersItself.insert(id)
            }
        }
        if e.provider == .codex, e.event == "PreToolUse", !s.waits.isEmpty {
            // Permission can arrive ahead of its own tool start or a parallel
            // one. Allow one second for those hooks, even after a host visit.
            let inFront = isFrontmost(s.row(at: e.at))
            for (key, wait) in s.waits where key.scope == scope && wait.request == nil &&
                e.at.timeIntervalSince(wait.since) > 1 &&
                (inFront || wait.seenInFront.map({ $0 <= e.at }) == true) {
                s.waits[key] = nil
            }
        }
        // A new request after one that has probably been answered calls again.
        let isNew = s.waits[WaitKey(e)].map { s.mayBeGone($0, at: e.at) } == true
        s.last = max(s.last, e.at)
        if parent {
            s.turn = e.turn ?? s.turn
            if let title = e.title, s.title == nil || !(prompt || e.event == "Working") ||
                title.split(maxSplits: 2, whereSeparator: \.isWhitespace).count == 3 {
                s.title = String(title.prefix(60))
            }
            if e.application != nil || e.applicationPID != nil {
                s.application = e.application
                s.applicationPID = e.applicationPID
                s.conversation = e.conversation
            }
            s.tty = e.tty ?? s.tty
            s.project = e.project ?? s.project
            if s.owner <= 1 { s.owner = e.owner; s.birth = ownerBirth }
        }
        if latePrompt { tick(); return }
        if !parent && s.helpers.count < 128 { s.helpers.insert(scope) }
        if let task = e.task, s.tasks.count < 256 || s.tasks[task] != nil {
            s.tasks[task] = e.removed == true ? nil : e.completed ?? (e.event == "TaskCompleted")
        }
        if parent, let steps = e.steps { s.list = steps }
        if let reason {
            let key = WaitKey(e)
            if let current = s.waits[key], !isNew, current.repeats(e) {
                // A repeated hook for a known request is not a new alert.
                if !current.confirmed { s.nextCheck = .distantPast }
            } else {
                let wait = Wait(e, reason: reason)
                if e.provider == .codex, parent, s.birth != nil, s.tty != nil, Self.isCommand(e.tool) {
                    wait.baseline = children(s.owner)
                }
                wait.alone = e.provider == .codex && s.knowsApp && !isInFront(s.row(at: e.at))
                s.waits[key] = wait
                s.nextCheck = e.at.addingTimeInterval(0.06)
            }
            if e.provider.info.quietLimit != nil, let wait = s.waits[key] {
                wait.askedAt = max(wait.askedAt, e.at)
                wait.visited = nil
                wait.wasInFront = isInFront(s.row(at: e.at))
            }
        } else {
            // Qwen says only this after Escape at a request, and no Stop.
            let gaveUp = e.reason == "idle_prompt" && e.provider != .claude && s.waits.keys.contains { $0.scope == scope }
            // Completion hooks already resolved just the matching calls in
            // reconcile. Other parallel tools do not dismiss an open wait.
            switch e.event {
            case "PermissionDenied", "PostToolUse", "PostToolUseFailure", "SubagentStart": break
            case "PreToolUse": break
            case "SubagentStop" where parent: break
            default: s.waits = s.waits.filter { $0.key.scope != scope }
            }
            switch e.event {
            case "Notification" where e.reason == "auth_success": s.work = "Working"
            case "SessionEnd", "Interrupt", "StopFailure", "Stop", "Notification", "SubagentStop":
                if !parent {
                    s.helpers.remove(scope)
                    if s.helpers.isEmpty, s.ended != nil { s.stoppedAt = e.at }
                } else if e.event != "SubagentStop" {
                    let state: AgentState = e.event == "StopFailure" ? .failed :
                        (e.event == "Stop" || e.reason == "idle_prompt" && !gaveUp ? .finished : .stopped)
                    if state == .finished, !s.helpers.isEmpty {
                        s.ended = state
                    } else {
                        s.end(state, at: e.at)
                    }
                }
            case "PreToolUse": if parent { s.work = work(e.tool) }
            case "PostToolUse", "PostToolUseFailure", "Working": if parent { s.work = "Working" }
            default: break
            }
        }
        if s.owner > 1 && s.birth == nil && s.stoppedAt == nil { s.end(.stopped, at: e.at) }
        let done = s.ended == .finished && s.stoppedAt != nil && e.at.timeIntervalSince(s.start) > 60
        // A wait group tells about its own members.
        if done, reminds, s.knowsApp, !isGrouped(s.groupKey) {
            s.unseen = true
            s.remindAt = Reminder.first(Reminder.finished, from: e.at)
        }
        tick()
        if !sleeping, done, !rows.contains(where: { $0.state == .waiting }) {
            onFinished?(s.row(at: now()))
        }
    }

    /// Somebody touched the Mac with the agent's app in front. That may be
    /// another chat, but only the app itself knows which one is open.
    private func see(_ s: Session, lastInput: Date) {
        if let end = s.stoppedAt, lastInput > end { s.unseen = false }
    }

    /// Switched off, nothing stays in the list for longer. Switched on, what
    /// has waited for long doesn't call at once.
    func setReminds(_ on: Bool) {
        guard on != reminds else { return }
        reminds = on
        let time = now()
        for s in sessions.values {
            if !on { s.unseen = false }
            for wait in s.waits.values where on { wait.remindAt = Reminder.next(Reminder.waiting, from: wait.since, at: time) }
        }
        tick()
    }

    /// Visiting some agents' wait only acknowledges Arrive's mark. We have
    /// no evidence of the user's decision until the next matching tool event.
    func didOpen(_ row: AgentRow) {
        if let finished = sessions[row.id], finished.unseen { finished.unseen = false; tick() }
        guard row.provider.info.openingAnswers, let session = sessions[row.id],
              session.waits.values.contains(where: \.needsAttention) else { return }
        for wait in session.waits.values where wait.needsAttention {
            wait.opened = true
            wait.baseline = nil
        }
        session.work = "Opened"
        tick()
    }

    /// The conversation itself waits, not one of its helpers.
    func isWaiting(_ provider: AgentProvider, session: String) -> Bool {
        sessions[provider.rawValue + ":" + session]?.waits.keys.contains { $0.scope.isEmpty } == true
    }

    /// Allow or Deny was pressed here. The agent says nothing more until its
    /// tool ends, which can take a while.
    func didAnswer(_ provider: AgentProvider, session: String) {
        guard let session = sessions[provider.rawValue + ":" + session] else { return }
        session.waits = session.waits.filter { !$0.key.scope.isEmpty }
        tick()
    }

    func sleep() {
        sleeping = true
        timer?.cancel()
        timer = nil
        lookup = nil
        alertAt = nil
    }

    func wake() {
        sleeping = false
        nextOwnerCheck = .distantPast
        nextList = .distantPast
        for s in sessions.values {
            s.nextCheck = .distantPast
            if s.provider == .claude {
                for wait in s.waits.values {
                    wait.confirmed = false
                    wait.listedBusy = false
                }
            }
        }
        tick()
    }

    func disconnect(_ provider: AgentProvider) {
        sessions = sessions.filter { $0.value.provider != provider }
        if provider == .codex { answersItself.removeAll(); ownTurns.removeAll() }
        if provider == .claude { lookup = nil }
        tick()
    }

    func stop() {
        sleep()
        sessions.removeAll()
        publish([])
    }

    private nonisolated static func isCommand(_ tool: String?) -> Bool {
        ["bash", "exec_command", "shell", "shell_command"].contains(tool?.lowercased() ?? "")
    }

    private func work(_ tool: String?) -> String {
        if Self.isCommand(tool) { return "Running a command" }
        switch tool?.lowercased() {
        case "edit", "multiedit", "write", "apply_patch", "notebookedit": return "Editing files"
        case "read", "read_file", "glob", "grep", "list", "list_dir": return "Reading files"
        case "websearch", "webfetch", "web_search": return "Searching the web"
        default: return "Working"
        }
    }

    private func waitReason(_ e: AgentPacket) -> String? {
        if e.event == "Elicitation" { return "Has a question" }
        if e.event == "PreToolUse", e.tool == "request_user_input" || e.tool == "AskUserQuestion" {
            return "Has a question"
        }
        if e.event == "Notification" {
            switch e.reason {
            case "agent_needs_input", "elicitation_dialog": return "Has a question"
            case "elicitation_url_dialog", "auth_required": return "Needs sign-in"
            case "permission_prompt": break
            default: return nil
            }
        } else if e.event != "PermissionRequest" { return nil }
        if Self.isCommand(e.tool) { return "Wants to run a command" }
        if e.tool == "AskUserQuestion" || e.tool == "request_user_input" { return "Has a question" }
        return "Needs approval"
    }

    // One scheduler for all sessions. No heartbeat for the hook to maintain,
    // and no wakeups when the last row has gone away.
    func tick() {
        guard !sleeping else { return }
        timer?.cancel()
        timer = nil
        let time = now()
        var checkClaude = false
        for s in sessions.values where s.unseen && isInFront(s.row(at: time)) { see(s, lastInput: lastInput()) }
        for s in sessions.values where s.waits.values.contains(where: { $0.visited == nil }) {
            s.look(inFront: isInFront(s.row(at: time)), lastInput: lastInput(), at: time)
        }
        if time >= nextOwnerCheck {
            nextOwnerCheck = time.addingTimeInterval(1)
            for s in sessions.values {
                if let end = s.stoppedAt {
                    if time.timeIntervalSince(end) >= (s.unseen ? 3_600 : 60) { sessions[s.id] = nil }
                } else if s.birth == nil && time.timeIntervalSince(s.last) >= 600 {
                    // Without an owner we can't claim either liveness or exit.
                    sessions[s.id] = nil
                } else if let identity = s.birth, birth(s.owner) != identity {
                    s.end(.stopped, at: time)
                    checkClaude = checkClaude || s.provider == .claude
                } else if s.isOver(at: time) {
                    // Some have no hook for a turn somebody stopped, and their
                    // app stays open. Don't show such a turn as working all day.
                    s.end(.stopped, at: time)
                }
            }
        }
        var delay = max(0.01, nextOwnerCheck.timeIntervalSince(time))
        for s in sessions.values where !s.waits.isEmpty {
            if s.provider == .claude {
                let due = s.nextCheck.timeIntervalSince(time)
                if due <= 0 {
                    checkClaude = true
                    if nextList > time { delay = min(delay, nextList.timeIntervalSince(time)) }
                }
                else { delay = min(delay, due) }
            } else {
                checkCommand(s, at: time)
            }
            // Claude falls back to the same deadline when no listing has
            // arrived or its session is absent. A positive busy result gets
            // a second sample after one second before clearing.
            for wait in s.waits.values where !wait.confirmed && !wait.listedBusy {
                // A denial or answer usually follows well within this interval.
                let review = answersItself.contains(s.id) && wait.request == nil && wait.reason != "Has a question"
                let left = wait.since.addingTimeInterval(review ? Self.review : 0.3).timeIntervalSince(time)
                if left > 0 { delay = min(delay, left) }
                else {
                    wait.confirmed = true
                    if review { answersItself.remove(s.id) }
                }
            }
            if s.waits.values.contains(where: { $0.baseline != nil }) { delay = min(delay, 0.2) }
        }
        let ordered = sessions.values.map { $0.row(at: time) }.sorted {
            if ($0.state == .waiting) != ($1.state == .waiting) { return $0.state == .waiting }
            if ($0.state == .working) != ($1.state == .working) { return $0.state == .working }
            if ($0.state == .quiet) != ($1.state == .quiet) { return $0.state == .quiet }
            if $0.since == $1.since { return $0.id < $1.id }
            return $0.state == .waiting ? $0.since < $1.since : $0.since > $1.since
        }
        publish(ordered)
        onTick?()
        let fresh = sessions.values.flatMap { session in
            session.waits.values.filter { $0.needsAttention && !$0.notified }.map { (session.id, $0) }
        }
        let (reminders, unseen) = missed(ordered, at: time)
        if fresh.isEmpty { alertAt = nil }
        else if alertAt == nil { alertAt = time.addingTimeInterval(0.08) }
        if let alertAt, alertAt > time {
            delay = min(delay, alertAt.timeIntervalSince(time))
        } else if !fresh.isEmpty || !reminders.isEmpty {
            fresh.forEach { $0.1.notified = true }
            reminders.forEach { $0.1.remindAt = Reminder.next(Reminder.waiting, from: $0.1.since, at: time) }
            alertAt = nil
            let triggers = Set((fresh.isEmpty ? reminders : fresh).map { $0.0 })
            if !reminders.isEmpty { remindedAt = time }
            onAttention?(ordered.filter { triggers.contains($0.id) }, !fresh.isEmpty)
        }
        if !unseen.isEmpty {
            remindedAt = time
            for s in unseen { s.remindAt = s.stoppedAt.flatMap { Reminder.next(Reminder.finished, from: $0, at: time) } }
            onUnseen?(unseen.map { $0.row(at: time) })
        }
        // Only finished turns are left, some for an hour. Leaving their app is
        // heard at once, so looking now and then is enough.
        if sessions.values.allSatisfy({ $0.stoppedAt != nil }) { delay = 5 }
        if automatic && !sessions.isEmpty {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0.01, delay))) } catch { return }
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
        if checkClaude && lookup == nil && time >= nextList { refresh(at: time) }
    }

    /// What to call again for now. One call for all that is due within a
    /// minute, and none for five minutes after that.
    private func missed(_ ordered: [AgentRow], at time: Date) -> (waits: [(String, Wait)], finished: [Session]) {
        guard reminds, remindedAt.map({ time.timeIntervalSince($0) >= 299 }) != false else { return ([], []) }
        let calling = Set(ordered.filter { $0.state == .waiting }.map(\.id))
        let waits = sessions.values.filter { calling.contains($0.id) }.flatMap { session in
            session.waits.values.filter { wait in
                // Claude itself lists what still waits. Where nobody can be
                // asked, a visit to the app may have been the answer.
                wait.needsAttention && wait.notified && wait.remindAt != nil &&
                    (session.provider == .claude && wait.listed ||
                        session.knowsApp && wait.visited == nil && wait.seenInFront == nil)
            }.map { (session.id, $0) }
        }
        let finished = calling.isEmpty ? sessions.values.filter { $0.unseen && $0.remindAt != nil } : []
        guard (waits.compactMap(\.1.remindAt) + finished.compactMap(\.remindAt)).contains(where: { $0 <= time }),
              // Nobody hears it in an empty room. It waits until somebody is back.
              time.timeIntervalSince(lastInput()) <= 120 else { return ([], []) }
        let soon = time.addingTimeInterval(60)
        return (waits.filter { $0.1.remindAt.map { $0 <= soon } == true },
                finished.filter { $0.remindAt.map { $0 <= soon } == true }
                    .sorted { ($0.stoppedAt ?? time) > ($1.stoppedAt ?? time) })
    }

    private func publish(_ ordered: [AgentRow]) {
        guard rows != ordered else { return }
        rows = ordered
        onChange?()
    }

    /// A long terminal command gets no approval hook. Only use a persistent
    /// *new* child in an unshared CLI session to clear the mark. Never infer
    /// a decision from it. Short commands clear through PostToolUse.
    private func checkCommand(_ s: Session, at time: Date) {
        guard let (key, wait) = s.waits.first(where: { $0.value.baseline != nil }),
              let baseline = wait.baseline else { return }
        guard s.waits.count == 1, (s.inFlight[""]?.count ?? 0) <= 1 else {
            for candidate in s.waits.values { candidate.baseline = nil }
            return
        }
        guard time.timeIntervalSince(wait.priorAt) >= 0.08 else { return }
        wait.priorAt = time
        guard s.helpers.isEmpty, s.application != "com.openai.codex", s.application != "com.openai.chat",
              !sessions.values.contains(where: { $0 !== s && $0.owner == s.owner }),
              let live = children(s.owner) else {
            wait.baseline = nil
            return
        }
        let new = live.subtracting(baseline)
        if !new.isDisjoint(with: wait.prior) {
            s.waits[key] = nil
            s.work = "Running a command"
        } else {
            wait.prior = new
        }
    }

    private func refresh(at time: Date) {
        let token = UUID()
        lookup = token
        nextList = time.addingTimeInterval(0.2)
        let pending = sessions.values.filter { $0.provider == .claude && !$0.waits.isEmpty }
        let snapshot = pending.map { session in
            session.nextCheck = .distantFuture
            return (session.id, session.waits.mapValues { (wait: $0, parallelCheck: $0.parallelCheck) })
        }
        let owners = pending.compactMap { session in
            session.birth.map { AgentMonitor.Owner(pid: session.owner, birth: $0) }
        }
        list(owners) { [weak self] listing in
            guard let self, self.lookup == token else { return }
            self.lookup = nil
            let time = self.now()
            for (id, waits) in snapshot {
                guard let s = self.sessions[id] else { continue }
                var next = Date.distantFuture
                for (key, sample) in waits {
                    let wait = sample.wait
                    guard s.waits[key] === wait, sample.parallelCheck == wait.parallelCheck else { continue }
                    let age = time.timeIntervalSince(wait.since)
                    next = min(next, time.addingTimeInterval(age < 120 ? 2 : 10))
                    guard let entry = listing?[s.session] else {
                        // Ordinary missing listings use the hook fallback.
                        // New work from another tool is stronger evidence.
                        if sample.parallelCheck != nil { s.waits[key] = nil }
                        wait.listedBusy = false
                        wait.listed = false
                        continue
                    }
                    guard entry.status == "waiting" else {
                        if age >= 1 { s.waits[key] = nil }
                        else {
                            wait.listedBusy = true
                            next = min(next, wait.since.addingTimeInterval(1))
                        }
                        continue
                    }
                    wait.listedBusy = false
                    wait.listed = true
                    wait.parallelCheck = nil
                    switch entry.waitingFor {
                    case "input needed": wait.reason = "Has a question"
                    case "permission prompt", "sandbox request", "worker request":
                        if wait.reason != "Wants to run a command" { wait.reason = "Needs approval" }
                    case "dialog":
                        if wait.reason != "Needs sign-in" { wait.reason = "Has a question" }
                    default: break
                    }
                    wait.confirmed = true
                }
                // An intervening hook may have requested an earlier check.
                s.nextCheck = min(s.nextCheck, next)
            }
            self.tick()
        }
    }
}
