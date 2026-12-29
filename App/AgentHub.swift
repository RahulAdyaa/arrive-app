import AppKit
import ArriveIPC
import ServiceManagement

extension AgentProvider {
    var displayName: String { info.name }
    var reportsUsage: Bool { info.reportsUsage }
    var takesAnswers: Bool { info.takesAnswers }
}

/// Only opt-ins live in defaults. Observations, destinations and titles
/// belong to this receiver lifetime, including after a disconnect.
@MainActor
final class AgentHub {
    private let defaults: UserDefaults
    private let tracker: AgentTracker
    private let connection: AgentConnection
    let usage = AgentUsage()
    let answers: AgentAnswers
    private(set) var answering: Set<AgentProvider> = []
    /// Requests whose conversation was seen waiting.
    private var matched: Set<UUID> = []
    private var receiver: AgentServer?
    private var paths: HubPaths?
    private var observed: [AgentProvider: Set<String>] = [:]
    private(set) var enabled: Set<AgentProvider>
    private(set) var titles: Bool
    private(set) var sounds: Bool
    private(set) var reminds: Bool
    private(set) var busy = false
    private(set) var issue: String?
    /// While setup connects several, one after another.
    private(set) var connecting: AgentProvider?
    private(set) var failures: [AgentProvider: String] = [:]
    /// Setup's buttons for the agents' own apps. See AgentSteps.
    var apps = AgentApps.real
    /// Kept across a restart: an app that was opened since then knows Arrive.
    lazy var connectedAt: [AgentProvider: Date] = Dictionary(
        uniqueKeysWithValues: (defaults.dictionary(forKey: "agentsConnectedAt") as? [String: Date] ?? [:])
            .compactMap { name, date in AgentProvider(rawValue: name).map { ($0, date) } }) {
        didSet {
            defaults.set(Dictionary(uniqueKeysWithValues: connectedAt.map { ($0.rawValue, $1) }), forKey: "agentsConnectedAt")
        }
    }
    /// Asks Codex what the person decided. Set at the start, as the finder is.
    var codex: CodexTrust?
    var codexTrusted: Bool?
    var codexAsked = false
    var askingCodex = false
    var codexStamp: String?
    /// The line about a step that is left was closed. Setup still shows it.
    private(set) lazy var laterSteps = Set((defaults.stringArray(forKey: "agentStepsLater") ?? [])
        .compactMap(AgentProvider.init(rawValue:)))
    var reopening: Set<AgentProvider> = []
    /// Asked to quit, but it didn't.
    var stayedOpen: Set<AgentProvider> = []
    private var lastChime: ContinuousClock.Instant?
    // A reminder may refresh in place. Never retarget it to a
    // different session (in particular, a long-running Codex command).
    private var reminderIDs: Set<String>?
    private var stopped = false
    var onChange: (() -> Void)?
    var onEvent: ((NotchEvent) -> Void)?
    var chime: () -> Void = { NSSound(named: "Pop")?.play() }
    var jump: (AgentRow) -> Bool = { AgentOpen.open($0) }
    var isFrontmost: (AgentRow) -> Bool = { AgentOpen.isFrontmost($0) }
    /// macOS only says how long ago that was, not which key or where.
    var lastInput: () -> Date = {
        .now - CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    init(defaults: UserDefaults, tracker: AgentTracker? = nil, connection: AgentConnection = AgentConnection(),
         answers: AgentAnswers? = nil) {
        self.defaults = defaults
        self.answers = answers ?? AgentAnswers()
        self.tracker = tracker ?? AgentTracker()
        self.connection = connection
        sounds = defaults.object(forKey: "agentSounds") as? Bool ?? true
        reminds = defaults.object(forKey: "agentReminders") as? Bool ?? true
        titles = defaults.object(forKey: "agentTitles") as? Bool ?? true
        enabled = Set((defaults.stringArray(forKey: "agentProviders") ?? []).compactMap(AgentProvider.init(rawValue:)))
        answering = Set((defaults.stringArray(forKey: "agentAnswerProviders") ?? [])
            .compactMap(AgentProvider.init(rawValue:))).intersection(enabled).filter(\.takesAnswers)
        self.answers.onChange = { [weak self] in self?.onChange?() }
        self.answers.onAnswered = { [weak self] ask in
            guard let self, !self.answers.pending.contains(where: {
                $0.provider == ask.provider && $0.session == ask.session
            }) else { return }
            self.tracker.didAnswer(ask.provider, session: ask.session)
        }
        self.tracker.isInFront = { [weak self] in self?.isFrontmost($0) == true }
        self.tracker.lastInput = { [weak self] in self?.lastInput() ?? .distantPast }
        self.tracker.onTick = { [weak self] in self?.settle() }
        usage.onChange = { [weak self] in self?.onChange?() }
        usage.onWarning = { [weak self] in self?.onEvent?($0) }
        let optedIn = Set((defaults.stringArray(forKey: "agentUsageProviders") ?? []).compactMap(AgentProvider.init(rawValue:)))
        usage.configure(enabled.intersection(optedIn))
        self.tracker.onChange = { [weak self] in
            guard let self else { return }
            self.usage.setWorking(self.tracker.rows.contains { $0.state == .working })
            self.onChange?()
        }
        self.tracker.onFinished = { [weak self] row in
            guard let self else { return }
            self.onEvent?(NotchEvent(finished: self.shown(row)))
        }
        self.tracker.onAttention = { [weak self] triggers, isNew in
            // An older background wait must not cause a fresh foreground
            // request to chime. Keep all rows and the resting mark visible.
            guard let self else { return }
            // The tracker knows whether somebody has been there since.
            let eligible = isNew ? self.waiting.filter { !self.isFrontmost($0) } : self.waiting
            let ids = Set(triggers.map(\.id))
            let due = eligible.filter { ids.contains($0.id) }
            guard !due.isEmpty, let event = NotchEvent(waiting: isNew ? eligible : due) else { return }
            self.reminderIDs = isNew ? nil : ids
            self.chimeOnce()
            self.onEvent?(event)
        }
        self.tracker.onUnseen = { [weak self] rows in
            guard let self, let event = NotchEvent(unseen: rows.map(self.shown)) else { return }
            self.chimeOnce()
            self.onEvent?(event)
        }
        self.tracker.setReminds(reminds)
    }

    private func chimeOnce() {
        guard sounds, lastChime.map({ $0.duration(to: .now) >= .milliseconds(300) }) ?? true else { return }
        lastChime = .now
        chime()
    }

    var rows: [AgentRow] {
        titles && answers.pending.isEmpty ? tracker.rows : tracker.rows.map(shown)
    }

    func canAnswer(_ id: String) -> Bool {
        answers.pending.contains { $0.provider.rawValue + ":" + $0.session == id }
    }

    private func shown(_ row: AgentRow) -> AgentRow {
        var row = row
        if !titles { row.title = nil }
        row.canAnswer = canAnswer(row.id)
        return row
    }

    var waiting: [AgentRow] { rows.filter { $0.state == .waiting } }
    var alertRows: [AgentRow] {
        waiting.filter { row in reminderIDs.map { $0.contains(row.id) } ?? !isFrontmost(row) }
    }

    func start(_ paths: HubPaths) {
        self.paths = paths
        guard !enabled.isEmpty else { return }
        // A separate profile has no part in the real agents' link.
        if ProcessInfo.processInfo.environment["ARRIVE_HOME"] == nil { connection.repairLink() }
        _ = listen()
    }

    private func listen() -> Bool {
        if receiver != nil { return true }
        guard let paths, !stopped else { return false }
        let server = AgentServer(paths: paths, onUsage: { [weak self] sample in
            DispatchQueue.main.async { self?.usage.receive(.claude, sample) }
        }, onAsk: { [weak self] ask in
            DispatchQueue.main.async { self?.asked(ask) }
        }, onAskEnded: { [weak self] id in
            DispatchQueue.main.async { self?.answers.end(id) }
        }) { [weak self] packet in
            DispatchQueue.main.async { self?.receive(packet) }
        }
        do {
            try server.start()
            receiver = server
            answers.send = { [weak server] id, allow in server?.answer(id, allow: allow) == true }
            answers.dismiss = { [weak server] id in server?.dismiss(id) }
            return true
        } catch {
            issue = "Couldn’t start the agent receiver. Check the Arrive folder and reopen Arrive."
            onChange?()
            return false
        }
    }

    func receive(_ packet: AgentPacket) {
        guard !stopped, enabled.contains(packet.provider) else { return }
        let place: String
        let own = packet.provider.info.apps.first { $0.id.caseInsensitiveCompare(packet.application ?? "") == .orderedSame }
        switch packet.application?.lowercased() {
        case "com.apple.terminal": place = "Terminal"
        case "com.googlecode.iterm2": place = "iTerm2"
        case _ where own != nil: place = own!.name + " app"
        default:
            if let pid = packet.applicationPID, let app = NSRunningApplication(processIdentifier: pid),
               app.activationPolicy == .regular, let name = app.localizedName {
                place = name
            } else {
                place = packet.tty == nil ? "Hook" : "Command line"
            }
        }
        if observed[packet.provider, default: []].insert(place).inserted {
            if !worked.contains(packet.provider) { saveWorked(worked.union([packet.provider])) }
            onChange?()
        }
        tracker.receive(packet, isFrontmost: isFrontmost)
    }

    func asked(_ ask: AgentAsk) {
        guard !stopped, answering.contains(ask.provider) else { answers.dismiss(ask.id); return }
        answers.add(ask)
        settle()
        // The event that says "waiting" travels on its own. Without it Arrive
        // couldn't tell when the request is over.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.matched.contains(ask.id) else { return }
            self.answers.withdraw(ask.id)
        }
    }

    /// Claude lets the hook wait on after an answer in its own window.
    private func settle() {
        matched.formIntersection(answers.pending.map(\.id))
        for ask in answers.pending {
            if tracker.isWaiting(ask.provider, session: ask.session) { matched.insert(ask.id) }
            else if matched.contains(ask.id) { answers.withdraw(ask.id) }
        }
    }

    func hostLeftForeground(pid: Int32, bundle: String?, launched: Date?) {
        guard !stopped, !enabled.isEmpty else { return }
        tracker.hostLeftForeground {
            AgentOpen.matches($0, pid: pid, bundle: bundle, launched: launched)
        }
    }

    func status(_ provider: AgentProvider) -> String {
        guard enabled.contains(provider) else { return "Off" }
        if let places = observed[provider], !places.isEmpty {
            return "Connected · " + places.sorted().joined(separator: ", ")
        }
        if worked.contains(provider) { return "No task seen since Arrive opened." }
        // Codex has said yes since. Its settings need no more visit.
        if provider == .codex, codexTrusted == true { return "Waiting for its first task." }
        return "No task seen yet. " + provider.info.nextStep
    }

    /// Looks which agents are on this Mac. Set at the start, so that no test
    /// depends on the Mac it runs on.
    var finder: (() -> [AgentProvider])?
    private var found: [AgentProvider] = []
    private var looked: Date?
    /// Said no: the line was closed, the tick was off, or it was disconnected.
    private lazy var declined = Set((defaults.stringArray(forKey: "agentsDeclined") ?? [])
        .compactMap(AgentProvider.init(rawValue:)))
    var unconnected: [AgentProvider] { found.filter { !enabled.contains($0) && !declined.contains($0) } }

    /// At most every ten minutes.
    func findAgents(at now: Date = .now) {
        guard !stopped, let finder, looked.map({ now.timeIntervalSince($0) >= 600 }) ?? true else { return }
        looked = now
        let next = finder()
        guard next != found else { return }
        found = next
        onChange?()
    }

    func decline(_ providers: [AgentProvider]) {
        guard !declined.isSuperset(of: providers) else { return }
        declined.formUnion(providers)
        defaults.set(declined.map(\.rawValue).sorted(), forKey: "agentsDeclined")
        onChange?()
    }

    func leaveStep(_ provider: AgentProvider) { saveLater(laterSteps.union([provider])) }

    private func saveLater(_ providers: Set<AgentProvider>) {
        guard providers != laterSteps else { return }
        laterSteps = providers
        defaults.set(providers.map(\.rawValue).sorted(), forKey: "agentStepsLater")
        onChange?()
    }

    /// Every new connection begins with its own steps.
    private func beginSteps(_ provider: AgentProvider) {
        connectedAt[provider] = .now
        saveLater(laterSteps.subtracting([provider]))
        guard provider == .codex else { return }
        codexTrusted = nil
        codexAsked = false
        codexStamp = nil
        checkCodex()
    }

    func declineUnconnected() { decline(unconnected) }

    static func unconnectedLine(_ providers: [AgentProvider]) -> String? {
        guard let first = providers.first?.displayName else { return nil }
        switch providers.count {
        case 1: return first + " isn’t connected"
        case 2: return "\(first) and \(providers[1].displayName) aren’t connected"
        default: return "\(first) and \(providers.count - 1) more aren’t connected"
        }
    }

    /// True once this Arrive has received a real event from it.
    func hasReported(_ provider: AgentProvider) -> Bool { observed[provider]?.isEmpty == false }

    /// Agents that have reported at least once since they were connected, also
    /// before a restart. The person has nothing left to do for them.
    private(set) lazy var worked = Set((defaults.stringArray(forKey: "agentsWorked") ?? [])
        .compactMap(AgentProvider.init(rawValue:))).intersection(enabled)

    private func saveWorked(_ providers: Set<AgentProvider>) {
        worked = providers
        defaults.set(providers.map(\.rawValue).sorted(), forKey: "agentsWorked")
    }

    func hasTask(_ provider: AgentProvider) -> Bool {
        tracker.rows.contains { $0.provider == provider && [.working, .waiting, .quiet].contains($0.state) }
    }

    /// Several at once, each on its own: one that fails doesn't stop the rest.
    func connect(_ providers: [AgentProvider]) {
        let new = providers.filter { !enabled.contains($0) }
        guard !busy, !stopped, !new.isEmpty else { return }
        issue = nil
        failures = [:]
        guard listen() else { return }
        busy = true
        Task {
            for provider in new {
                connecting = provider
                onChange?()
                do {
                    try await Task.detached(priority: .userInitiated) { [connection] in try connection.connect(provider) }.value
                    enabled.insert(provider)
                    beginSteps(provider)
                    defaults.set(enabled.map(\.rawValue).sorted(), forKey: "agentProviders")
                } catch {
                    failures[provider] = Self.explain(error)
                }
            }
            connecting = nil
            busy = false
            if enabled.isEmpty { receiver?.stop(); receiver = nil }
            onChange?()
        }
    }

    private static func explain(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ??
            "Couldn’t change hooks. Check the agent’s settings file and try again."
    }

    func configure(_ provider: AgentProvider) {
        guard !busy, !stopped else { return }
        let removing = enabled.contains(provider)
        issue = nil
        guard removing || listen() else { return }
        busy = true
        onChange?()
        Task {
            defer {
                busy = false
                if enabled.isEmpty { receiver?.stop(); receiver = nil }
                onChange?()
            }
            do {
                let restored = try await Task.detached(priority: .userInitiated) { [connection] in
                    if removing { return try connection.disconnect(provider) }
                    try connection.connect(provider)
                    return true
                }.value
                if !restored {
                    issue = "Claude is disconnected. Its status line has changes Arrive didn’t make, so Arrive left it alone."
                }
                if removing {
                    enabled.remove(provider)
                    decline([provider])
                    saveUsage(usage.enabled.subtracting([provider]))
                    saveAnswering(answering.subtracting([provider]))
                    observed.removeValue(forKey: provider)
                    connectedAt[provider] = nil
                    saveLater(laterSteps.subtracting([provider]))
                    stayedOpen.remove(provider)
                    saveWorked(worked.subtracting([provider]))
                    tracker.disconnect(provider)
                } else {
                    enabled.insert(provider)
                    beginSteps(provider)
                    failures[provider] = nil
                }
                defaults.set(enabled.map(\.rawValue).sorted(), forKey: "agentProviders")
            } catch {
                issue = Self.explain(error)
            }
        }
    }

    private func saveUsage(_ providers: Set<AgentProvider>) {
        guard providers != usage.enabled else { return }
        usage.configure(providers)
        defaults.set(providers.map(\.rawValue).sorted(), forKey: "agentUsageProviders")
    }

    func setUsage(_ provider: AgentProvider, enabled show: Bool) {
        guard !stopped, !busy, provider.reportsUsage, enabled.contains(provider), show != usage.enabled.contains(provider) else { return }
        issue = nil
        let next = show ? usage.enabled.union([provider]) : usage.enabled.subtracting([provider])
        if provider == .codex { saveUsage(next); return }
        guard !show || listen() else { return }
        busy = true
        onChange?()
        Task {
            defer { busy = false; onChange?() }
            do {
                try await Task.detached(priority: .userInitiated) { [connection] in
                    try connection.setClaudeUsage(show)
                }.value
                saveUsage(next)
            } catch {
                issue = (error as? LocalizedError)?.errorDescription ?? "Couldn’t update Claude’s status line."
            }
        }
    }

    private func saveAnswering(_ providers: Set<AgentProvider>) {
        guard providers != answering else { return }
        answering = providers
        if providers.isEmpty { answers.clear() }
        defaults.set(providers.map(\.rawValue).sorted(), forKey: "agentAnswerProviders")
    }

    func setAnswering(_ provider: AgentProvider, enabled turnOn: Bool) {
        guard !stopped, !busy, provider.takesAnswers, enabled.contains(provider), turnOn != answering.contains(provider),
              !turnOn || listen() else { return }
        issue = nil
        busy = true
        onChange?()
        Task {
            defer { busy = false; onChange?() }
            do {
                try await Task.detached(priority: .userInitiated) { [connection] in
                    try connection.setAnswers(provider, turnOn)
                }.value
                saveAnswering(turnOn ? answering.union([provider]) : answering.subtracting([provider]))
            } catch {
                issue = Self.explain(error)
            }
        }
    }

    func usageNote(_ provider: AgentProvider) -> String {
        if provider == .claude, usage.enabled.contains(.claude), !usage.reported.contains(.claude) {
            return "No reading yet. Claude in Terminal sends one after its first reply."
        }
        return provider == .claude
            ? "Backs up Claude’s settings and adds usage reporting to its status line. Turn this off to restore the original command."
            : "Checks with Codex at most once every five minutes while Arrive is open on screen or an agent is working."
    }

    var loginEnabled: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    func setLogin(_ turnOn: Bool) {
        issue = nil
        do {
            if turnOn { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            if SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            issue = "Couldn’t change Open at Login. Check Login Items in System Settings."
        }
        onChange?()
    }

    func toggleTitles() {
        titles.toggle()
        defaults.set(titles, forKey: "agentTitles")
        onChange?()
    }

    func toggleSounds() {
        sounds.toggle()
        defaults.set(sounds, forKey: "agentSounds")
        onChange?()
    }

    func toggleReminders() {
        reminds.toggle()
        defaults.set(reminds, forKey: "agentReminders")
        tracker.setReminds(reminds)
        onChange?()
    }

    @discardableResult
    func open(_ id: String, waitingOnly: Bool = false) -> Bool {
        guard !stopped, let row = tracker.rows.first(where: { $0.id == id }),
              enabled.contains(row.provider), row.canOpen, !waitingOnly || row.state == .waiting,
              jump(row) else { return false }
        tracker.didOpen(row)
        // Later, when the list or the panel that was clicked is gone.
        if let event = NotchEvent(lookFor: shown(row)) { DispatchQueue.main.async { [weak self] in self?.onEvent?(event) } }
        return true
    }

    func sleep() { usage.setAsleep(true); tracker.sleep() }
    func wake() { answers.hold(); tracker.wake(); usage.setAsleep(false) }
    func stop() {
        stopped = true
        usage.stop()
        answers.clear()
        receiver?.stop()
        receiver = nil
        tracker.stop()
        observed.removeAll()
    }
}
