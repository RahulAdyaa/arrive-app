import ArriveIPC
import Foundation
import Testing
@testable import Arrive

/// Calls again for what was missed. Nobody's real clock, mouse or apps.
@MainActor
final class ReminderTests {
    private var time = Date(timeIntervalSinceReferenceDate: 1_000)
    /// Nil while somebody uses the Mac all the time.
    private var left: Date?
    private var front: Int32 = 1
    /// What Claude's own list says. Nil: it has no answer.
    private var listed: [String: ClaudeStatus]?
    private var grouped = false
    private var calls: [NotchEvent] = [], chimes = 0
    private let suite = "ArriveReminders-" + UUID().uuidString
    private let defaults: UserDefaults
    private var tracker: AgentTracker!
    private var hub: AgentHub!

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(AgentProvider.allCases.map(\.rawValue), forKey: "agentProviders")
        tracker = AgentTracker(automatic: false, now: { [unowned self] in time }, birth: { _ in 1 }, children: { _ in nil },
                               list: { [unowned self] _, reply in reply(listed) })
        hub = AgentHub(defaults: defaults, tracker: tracker)
        tracker.isGrouped = { [unowned self] _ in grouped }
        hub.isFrontmost = { [unowned self] in $0.applicationPID == front }
        hub.lastInput = { [unowned self] in left ?? time }
        hub.jump = { _ in true }
        hub.chime = { [unowned self] in chimes += 1 }
        hub.onEvent = { [unowned self] in calls.append($0) }
    }

    isolated deinit {
        hub.stop()
        defaults.removePersistentDomain(forName: suite)
    }

    /// One look per five seconds, as long as nothing is written.
    private func pass(_ seconds: Double) {
        let end = time + seconds
        while time < end {
            time = min(end, time + 5)
            tracker.tick()
        }
    }

    private func send(_ event: String, _ provider: AgentProvider = .codex, session: String = "main", host: Int32? = 50,
                      tool: String? = nil, reason: String? = nil) {
        hub.receive(.init(provider: provider, session: session, event: event, at: time, owner: 41, project: "Example " + session,
                          tool: tool, reason: reason, applicationPID: host))
    }

    private func asks(_ provider: AgentProvider, session: String = "main", host: Int32? = 50) {
        send("UserPromptSubmit", provider, session: session, host: host)
        if provider == .claude { listed = [session: .init(sessionId: session, status: "waiting", waitingFor: "permission prompt")] }
        if [.claude, .codex].contains(provider) { send("PermissionRequest", provider, session: session, host: host, tool: "Bash") }
        else { send("Notification", provider, session: session, host: host, reason: "permission_prompt") }
        time += 0.4; tracker.tick()
        time += 0.1; tracker.tick()
    }

    private func finishes(_ session: String = "main", _ provider: AgentProvider = .claude, host: Int32? = 50, after: Double = 90) {
        send("UserPromptSubmit", provider, session: session, host: host)
        pass(after)
        send("Stop", provider, session: session, host: host)
    }

    @Test(arguments: [AgentProvider.claude, .codex, .gemini])
    func callsAgainUntilItIsAnswered(_ provider: AgentProvider) {
        asks(provider)
        #expect(calls.count == 1)
        pass(290)
        #expect(calls.count == 1)
        pass(15)
        #expect(calls.count == 2 && calls.last?.kind == .agent && calls.last?.provider == provider)
        pass(595)
        #expect(calls.count == 3)
        send("PostToolUse", provider, tool: "Bash")
        send("Stop", provider)
        calls = []
        front = 50 // Looks at the result as well.
        pass(4 * 3_600)
        #expect(calls.isEmpty)
    }

    @Test func fourRemindersInFourHoursAndTheMarkStays() {
        asks(.codex)
        pass(4 * 3_600)
        #expect(calls.count == 5 && hub.waiting.count == 1)
    }

    @Test func remindersHaveASoundThatCanBeSwitchedOff() async throws {
        asks(.codex)
        #expect(chimes == 1)
        try await Task.sleep(for: .milliseconds(330)) // Two at once are one sound.
        pass(305)
        #expect(chimes == 2)
        hub.toggleSounds()
        try await Task.sleep(for: .milliseconds(330))
        pass(600)
        #expect(chimes == 2 && calls.count == 3)
    }

    /// Its app may show another chat, and its list knows what still waits.
    @Test func claudeCallsAgainOverItsOwnApp() {
        front = 50
        asks(.claude)
        #expect(calls.isEmpty)
        pass(305)
        #expect(calls.count == 1 && hub.alertRows.count == 1)
    }

    /// After Escape there may be no news. Without the list, a visit counts.
    @Test func claudeWithoutItsListStopsAfterAVisit() {
        asks(.claude)
        listed = nil
        pass(20)
        front = 50; pass(5); front = 1
        pass(3_700)
        #expect(calls.count == 1)
    }

    /// Also those that don't get quiet, such as Cursor.
    @Test(arguments: AgentProvider.allCases.filter { $0 != .claude })
    func aVisitEndsTheReminders(_ provider: AgentProvider) {
        asks(provider)
        guard !hub.waiting.isEmpty else { return } // Never says that it waits.
        calls = []
        front = 50; pass(5); front = 1
        pass(3_700)
        #expect(calls.isEmpty, "\(provider)")
    }

    @Test func leavingTheAppIsAVisitToo() {
        asks(.codex)
        time += 1
        hub.hostLeftForeground(pid: 50, bundle: nil, launched: nil)
        pass(3_700)
        #expect(calls.count == 1)
    }

    @Test func withoutAKnownAppNobodyIsCalledAgain() {
        asks(.codex, host: nil)
        finishes("other", host: nil)
        calls = []
        pass(3_700)
        #expect(calls.isEmpty)
    }

    @Test func itWaitsForSomebodyToComeBackAndCallsOnce() {
        asks(.codex)
        left = time
        pass(1_700)
        #expect(calls.count == 1)
        left = nil
        pass(5)
        #expect(calls.count == 2)
        pass(290)
        #expect(calls.count == 2, "Not again after a minute, when 30 minutes are over")
    }

    @Test func aResultNobodySawStaysAndCallsTwice() {
        finishes()
        #expect(calls.map(\.subtitle) == ["Finished"].map { hub.rows[0].caption($0) })
        pass(305)
        #expect(calls.count == 2 && calls.last?.kind == .agentFinished)
        #expect(calls.last?.subtitle == hub.rows[0].caption("Finished 5 min ago"))
        pass(1_500)
        #expect(calls.count == 3)
        pass(1_700)
        #expect(calls.count == 3 && hub.rows.count == 1)
        pass(100)
        #expect(calls.count == 3 && hub.rows.isEmpty)
    }

    @Test func lookingOrOpeningEndsIt() {
        for way in ["look", "leave", "open"] {
            finishes(way)
            calls = []
            pass(100)
            #expect(hub.rows.count == 1)
            switch way {
            case "look": front = 50; pass(5); front = 1
            case "leave": hub.hostLeftForeground(pid: 50, bundle: nil, launched: nil)
            default: #expect(hub.open("claude:" + way))
            }
            pass(3_600)
            #expect(calls.filter { $0.kind == .agentFinished }.isEmpty && hub.rows.isEmpty, "\(way)")
        }
    }

    @Test func anAppInFrontOfNobodyIsNotSeen() {
        front = 50
        send("UserPromptSubmit", .claude)
        pass(60)
        left = time
        pass(60)
        send("Stop", .claude)
        pass(600)
        #expect(calls.count == 1 && hub.rows.count == 1)
        front = 1
        left = nil // Back, and straight to another app.
        pass(5)
        #expect(calls.count == 2)
    }

    @Test func severalResultsAreOneCall() {
        send("UserPromptSubmit", .claude, session: "a")
        send("UserPromptSubmit", .codex, session: "b", host: 51)
        pass(90)
        send("Stop", .claude, session: "a")
        pass(20)
        send("Stop", .codex, session: "b", host: 51)
        calls = []
        pass(600)
        #expect(calls.map(\.title) == ["2 agents finished"] && calls.first?.agentID == "codex:b")
    }

    /// Two agents that asked two minutes apart don't ring two minutes apart.
    @Test func neverTwoWithinFiveMinutes() {
        asks(.codex, session: "a")
        pass(120)
        asks(.gemini, session: "b", host: 51)
        calls = []
        var times: [Date] = []
        hub.onEvent = { [unowned self] _ in times.append(time) }
        pass(3 * 3_600)
        #expect(times.count >= 4)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1.timeIntervalSince($0) >= 299 })
    }

    @Test func aResultWaitsUntilNobodyIsNeeded() {
        finishes("done", host: 51)
        asks(.codex)
        calls = []
        pass(400)
        #expect(calls.allSatisfy { $0.kind == .agent })
    }

    @Test func aNewPromptEndsIt() {
        finishes()
        calls = []
        send("UserPromptSubmit", .claude)
        pass(1_000)
        #expect(calls.isEmpty && hub.rows.first?.state == .working)
    }

    @Test func aShortTurnGoesAsBefore() {
        finishes(after: 50)
        pass(65)
        #expect(calls.isEmpty && hub.rows.isEmpty)
    }

    /// Wait for Both tells about its members itself.
    @Test func aGroupIsNotRemindedOf() {
        grouped = true
        finishes()
        calls = []
        chimes = 0
        pass(400)
        #expect(calls.isEmpty && chimes == 0 && hub.rows.isEmpty)
    }

    @Test func switchedOffNothingCallsAgain() {
        #expect(hub.reminds)
        asks(.codex)
        finishes("done", host: 51)
        hub.toggleReminders()
        calls = []
        pass(3_700)
        #expect(calls.isEmpty && hub.waiting.count == 1 && hub.rows.count == 1)
        finishes("later", host: 51)
        calls = []
        pass(65)
        #expect(hub.rows.count == 1)
        let again = AgentHub(defaults: defaults)
        #expect(!again.reminds)
        again.stop()
    }

    @Test func switchedOnItDoesNotCallAtOnce() {
        hub.toggleReminders()
        asks(.codex)
        pass(1_000)
        calls = []
        hub.toggleReminders()
        pass(290)
        #expect(calls.isEmpty)
        pass(700)
        #expect(calls.count == 1)
    }

    /// A row that stays for an hour must not keep the Mac busy.
    @Test func aResultThatStaysIsLookedAtNowAndThen() async throws {
        var looks = 0
        let live = AgentTracker(birth: { _ in 1 }, children: { _ in nil }, list: { _, reply in reply(nil) })
        defer { live.stop() }
        live.isInFront = { _ in looks += 1; return false }
        let end = Date.now
        for (event, at) in [("UserPromptSubmit", end - 90), ("Stop", end)] {
            live.receive(.init(provider: .codex, session: "main", event: event, at: at, owner: 41, applicationPID: 50))
        }
        try await Task.sleep(for: .seconds(1))
        looks = 0
        try await Task.sleep(for: .seconds(3))
        #expect(live.rows.map(\.state) == [.finished] && looks == 0)
        try await Task.sleep(for: .seconds(2.5))
        #expect(looks == 1)
    }

    @Test func theNextOneIsNeverSooner() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        func next(_ after: Double, _ times: [TimeInterval] = Reminder.waiting) -> Double? {
            Reminder.next(times, from: start, at: start + after)?.timeIntervalSince(start)
        }
        #expect(next(300) == 900 && next(600) == 900 && next(840) == 1_800)
        #expect(next(1_800) == 3_600 && next(3_400) == nil && next(3_600) == nil)
        #expect(next(300, Reminder.finished) == 1_800 && next(1_800, Reminder.finished) == nil)
    }
}
