import ArriveIPC
import Foundation
import HubCore
import Testing
import UserNotifications
@testable import Arrive

@MainActor
struct AgentGroupTests {
    private final class Inputs {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var elapsed: TimeInterval = 0
        var now: Date { start + elapsed }
        var sounds = 0
        var alerts: [HubAlert] = []
        var events: [NotchEvent.Kind] = []
    }

    private let suite = "ArriveAgentGroup-" + UUID().uuidString
    private let input: Inputs
    private let tracker: AgentTracker
    private let model: HubModel

    init() {
        let fake = Inputs()
        input = fake
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(AgentProvider.allCases.map(\.rawValue), forKey: "agentProviders")
        tracker = AgentTracker(automatic: false, now: { fake.now }, birth: { _ in 1 },
                               children: { _ in [] }, list: { _, reply in reply(nil) })
        model = HubModel(defaults: defaults, agentTracker: tracker, clock: { fake.elapsed })
        model.agents.isFrontmost = { _ in false }
        model.agents.chime = { fake.sounds += 1 }
        model.onAlert = { fake.alerts.append($0) }
        model.onEvent = { fake.events.append($0.kind) }
    }

    private func finish() {
        model.stop()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func send(_ event: String, _ provider: AgentProvider = .codex, turn: String? = "one") {
        model.agents.receive(.init(provider: provider, session: "session", event: event, at: input.now,
                                   owner: provider == .codex ? 41 : 42, project: "Example",
                                   title: "Review this change", tool: "Bash", turn: turn))
    }

    private func advance(_ seconds: TimeInterval) {
        input.elapsed += seconds
        tracker.tick()
        model.tick()
    }

    @discardableResult
    private func job(_ source: String = "cli", finishing prior: Activity? = nil) throws -> Activity {
        let next = Activity(source: prior?.source ?? source, id: prior?.id ?? UUID().uuidString.lowercased(),
                            seq: prior == nil ? 1 : 2, title: "Example", state: prior == nil ? .running : .succeeded,
                            startedAt: prior?.startedAt ?? input.now, updatedAt: input.now)
        try model.accept(next)
        return next
    }

    @Test(arguments: ["cli", "chrome.downloads"], [true, false])
    func mixedGroupFinishesExactlyOnce(source: String, agentFirst: Bool) throws {
        defer { finish() }
        send("UserPromptSubmit")
        advance(62)
        let task = try job(source)
        let peek = NotchPeek(model: model)
        #expect(peek.waitTitle == "Wait for Both")
        model.waitForJobs(peek.selection)
        #expect(model.store.group?.agentStates.count == 1)
        advance(6)
        if agentFirst { send("Stop") } else { try job(finishing: task) }
        #expect(model.store.group?.readyCount == 1 && input.alerts.isEmpty)
        if agentFirst { try job(finishing: task) } else { send("Stop") }
        send("SessionEnd")
        #expect(input.alerts == [.allReady(2)])
        #expect(input.events.filter { $0 == .ready }.count == 1)
        #expect(!input.events.contains(.agentFinished))
        #expect(model.store.records.count == 1)
    }

    @Test func mutedGroupStillAsksForInputAndWaitsForActualCompletion() throws {
        defer { finish() }
        send("UserPromptSubmit")
        let task = try job()
        model.waitForSelection()
        model.toggleGroupAlerts()
        send("PermissionRequest")
        advance(0.31)
        advance(0.1)
        #expect(input.sounds == 1 && input.events.last == .agent)
        #expect(Summary(model).waitingCount == 1)
        try job(finishing: task)
        #expect(model.store.group?.readyCount == 1 && model.store.group?.isSettled == false)
        #expect(input.events.last == .agent)
        send("PostToolUse")
        #expect(model.store.group?.readyCount == 1)
        advance(61)
        send("Stop")
        #expect(model.store.group?.isReady == true && input.alerts.isEmpty)
        #expect(!input.events.contains(.ready) && !input.events.contains(.agentFinished))
    }

    @Test func agentsCanGroupWhileWaitingAndOutliveRowExpiry() {
        defer { finish() }
        send("PermissionRequest")
        advance(0.4)
        send("UserPromptSubmit", .claude)
        #expect(model.selected.count == 2)
        #expect(model.handlePanelCommand("\r"))
        send("Stop", .claude)
        advance(90)
        #expect(model.agents.rows.count == 1 && model.agents.waiting.count == 1)
        #expect(model.store.records.isEmpty && !model.store.hasLiveJobs)
        #expect(model.store.group?.readyCount == 1 && model.store.group?.hasLost == false)
        send("Stop")
        #expect(input.alerts == [.allReady(2)])
    }

    @Test func selectionAndHoverBelongToSpecificTurns() throws {
        defer { finish() }
        send("UserPromptSubmit")
        let key = try #require(model.agents.rows.first?.groupKey)
        let task = try job()
        let shown = NotchPeek(model: model)
        model.toggleJob(key)
        model.agents.toggleTitles()
        let download = try job("chrome.downloads")
        #expect(model.agents.rows.first?.groupKey == key && model.agents.rows.first?.title == nil)
        #expect(model.selected == [task.key, download.key])
        send("UserPromptSubmit", turn: "two")
        #expect(!model.selectable.contains(key) && model.selected.count == 3)
        model.waitForJobs(shown.selection)
        #expect(model.store.group == nil)
        model.waitForSelection()
        #expect(model.store.group?.members.count == 3)
        #expect(model.handlePanelCommand("d"))
        #expect(model.store.group == nil && model.agents.rows.first?.isActive == true)
        advance(61)
        send("Stop", turn: "two")
        #expect(input.events.contains(.agentFinished))
    }

    @Test(arguments: [0, 1, 2])
    func groupWordingDistinguishesTurnsFromSuccessfulJobs(agentCount: Int) throws {
        defer { finish() }
        let build = try job()
        let download = agentCount == 0 ? try job("chrome.downloads") : nil
        let providers = AgentProvider.allCases.prefix(agentCount)
        for provider in providers { send("UserPromptSubmit", provider) }
        model.waitForSelection()
        for provider in providers { send("Stop", provider) }
        if let download { try job(finishing: download) }
        try job(finishing: build)
        let count = max(2, agentCount + 1)
        #expect(input.alerts == [.allReady(count)])
        let alert = try #require(input.alerts.first)
        let card = NotchEvent(alert, model: model)
        let banner = model.notificationContent(for: alert)
        if agentCount == 0 {
            #expect(card.subtitle == "All jobs finished successfully")
            #expect(banner.body == "All 2 jobs finished successfully.")
        } else {
            #expect(card.subtitle == "Everything has finished")
            #expect(banner.body == (count == 2 ? "Both have finished." : "All 3 have finished."))
        }
    }

    @Test(arguments: AgentProvider.allCases, [true, false])
    func followUpKeepsOnlyTheActiveGroupMembership(provider: AgentProvider, waiting: Bool) throws {
        defer { finish() }
        send("UserPromptSubmit", provider)
        let task = try job()
        model.waitForSelection()
        let key = try #require(model.agents.rows.first?.groupKey)
        if waiting {
            send("PermissionRequest", provider)
            advance(0.4)
            #expect(model.agents.waiting.count == 1)
        }
        try job(finishing: task)
        send("UserPromptSubmit", provider, turn: "two")
        #expect(model.agents.rows.first?.groupKey == key && model.agents.rows.first?.state == .working)
        #expect(model.store.group?.readyCount == 1 && model.store.group?.isSettled == false)
        send("Stop", provider)
        send("UserPromptSubmit", provider)
        #expect(input.alerts.isEmpty)
        send("Stop", provider, turn: "two")
        #expect(input.alerts == [.allReady(2)])
    }

    @Test func followUpsWithoutTurnIDsRetainTheGroupAndRejectRetiredTurns() throws {
        defer { finish() }
        send("UserPromptSubmit", .claude)
        let task = try job()
        model.waitForSelection()
        try job(finishing: task)
        send("UserPromptSubmit", .claude, turn: nil)
        send("UserPromptSubmit", .claude, turn: nil)
        send("Stop", .claude)
        #expect(input.alerts.isEmpty && model.agents.rows.first?.isActive == true)
        send("Stop", .claude, turn: nil)
        #expect(input.alerts == [.allReady(2)])
    }

    @Test(arguments: ["Interrupt", "StopFailure", "Stop"])
    func promptAfterEndCannotAdoptOrRepairAnOldGroup(end: String) throws {
        defer { finish() }
        send("UserPromptSubmit", .claude)
        let task = try job()
        model.waitForSelection()
        let key = try #require(model.agents.rows.first?.groupKey)
        send(end, .claude)
        send("UserPromptSubmit", .claude, turn: "two")
        let fresh = try #require(model.agents.rows.first?.groupKey)
        #expect(fresh != key && !model.inGroup(fresh))
        send("Stop", .claude, turn: "two")
        try job(finishing: task)
        let group = try #require(model.store.group)
        #expect(group.isSettled)
        if end == "Stop" {
            #expect(input.alerts == [.allReady(2)])
        } else {
            #expect(group.agentStates[key] == (end == "Interrupt" ? .cancelled : .failed))
            #expect(input.alerts == [.groupIncomplete(group, failedJob: nil)])
        }
    }

    @Test(arguments: ["StopFailure", "Interrupt", "disconnect"])
    func missingOrFailedTurnCannotCompleteAsReady(_ end: String) throws {
        defer { finish() }
        send("UserPromptSubmit", .claude)
        let task = try job()
        model.waitForSelection()
        if end == "disconnect" { tracker.disconnect(.claude) }
        else { send(end, .claude) }
        try job(finishing: task)
        let group = try #require(model.store.group)
        #expect(group.isSettled && !group.isReady && group.readyCount == 1)
        #expect(group.failedCount == (end == "StopFailure" ? 1 : 0))
        #expect(group.cancelledCount == (end == "StopFailure" ? 0 : 1))
        #expect(input.alerts == [.groupIncomplete(group, failedJob: nil)])
    }

    @Test func shutdownDoesNotEmitAnIncompleteGroup() {
        send("UserPromptSubmit")
        send("UserPromptSubmit", .claude)
        model.waitForSelection()
        #expect(model.store.group?.isSettled == false)
        finish()
        #expect(input.alerts.isEmpty)
    }
}
