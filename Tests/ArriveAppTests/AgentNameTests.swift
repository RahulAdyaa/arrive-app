import ArriveIPC
import Foundation
import Testing
@testable import Arrive

@MainActor
struct AgentNameTests {
    private func row(_ provider: AgentProvider = .claude, title: String? = nil, project: String? = nil,
                     detail: String = "Working", state: AgentState = .working) -> AgentRow {
        AgentRow(id: "claude:a", provider: provider, session: "a", project: project, title: title,
                 detail: detail, state: state, since: .now - 45, owner: 42,
                 application: "com.apple.Terminal", tty: "/dev/ttys001")
    }

    @Test func taskThenFolderThenChat() {
        let task = row(title: "Write the launch video storyboard.", project: "acme")
        #expect(task.name == "Write the launch video storyboard.")
        #expect(task.status(task.detail) == "Working · acme")
        #expect(task.spokenName == "Claude, Write the launch video storyboard.")
        // The folder is already the name when no task is known.
        let folder = row(project: "acme")
        #expect(folder.name == "acme" && folder.status("Working") == "Working")
        #expect(row().name == "Claude chat" && row(.codex).name == "Codex chat")
        #expect(row(.codex).spokenName == "Codex chat")
        #expect(row(title: "Fix the build").status("Working") == "Working")
    }

    @Test func aRowSaysOnlyOnceHowLongAgo() {
        var old = row(.gemini, title: "Fix the build", detail: "Asked for approval 7 min ago", state: .waiting)
        old.saysWhen = true
        #expect(AgentLine(row: old, now: old.since + 430, compact: true, open: { _ in }).detail == "Gemini CLI · Asked for approval 7 min ago")
    }

    @Test func panelHoverAlertsAndVoiceOverShareTheName() throws {
        let waiting = row(title: "Fix the build", project: "acme", detail: "Has a question", state: .waiting)
        let line = AgentLine(row: waiting, now: waiting.since + 128, open: { _ in })
        #expect(line.description == "Claude, Fix the build, Needs you, Has a question, acme, 2m 8s")
        let alert = try #require(NotchEvent(waiting: [waiting]))
        #expect(alert.title == "Fix the build" && alert.subtitle == "Claude · Has a question · acme")
        #expect(alert.provider == .claude)
        let several = try #require(NotchEvent(waiting: [waiting, row(.codex, state: .waiting)]))
        #expect(several.title == "2 agents need you" && several.subtitle == "Claude · Has a question · Fix the build")
        let finished = NotchEvent(finished: row(.codex, project: "acme", state: .finished))
        #expect(finished.title == "acme" && finished.subtitle == "Codex · Finished" && finished.provider == .codex)
    }

    /// Two letters on a badge don't tell thirteen agents apart.
    @Test(arguments: AgentProvider.allCases)
    func everyAgentIsNamedOnce(_ provider: AgentProvider) throws {
        let name = provider.displayName
        let task = row(provider, title: "Fix the build", project: "acme", detail: "Needs approval", state: .waiting)
        #expect(task.caption(task.detail) == name + " · Needs approval · acme")
        #expect(AgentLine(row: task, now: task.since, open: { _ in }).detail == name + " · Needs approval · acme")
        #expect(AgentLine(row: task, now: task.since + 60, compact: true, open: { _ in }).detail.hasPrefix(name + " · Needs approval · waiting"))
        #expect(row(provider, project: "acme").caption("Working") == name + " · Working")
        // Already in the first line.
        #expect(row(provider).name == name + " chat" && row(provider).caption("Working") == "Working")
    }

    @Test func theListOffersOnlyWhatIsHereOrConnected() {
        #expect(AgentSettings.listed(found: [.gemini, .claude], enabled: [.kiro]) == [.claude, .gemini, .kiro])
        #expect(AgentSettings.listed(found: [], enabled: []) == [])
        // An unusual installation must not lock anybody out.
        #expect(AgentSettings.listed(found: [], enabled: [], all: true) == AgentProvider.allCases)
        #expect(AgentSettings.others([.claude, .gemini])?.contains("Kimi Code") == true)
        #expect(AgentSettings.others([.claude, .gemini])?.contains("Gemini CLI") == false)
        #expect(AgentSettings.others(AgentProvider.allCases) == nil)
    }

    @Test func alertsRespectHiddenTitles() throws {
        let suite = "ArriveAgentNames-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex"], forKey: "agentProviders")
        defaults.set(false, forKey: "agentTitles")
        var now = Date()
        let tracker = AgentTracker(automatic: false, now: { now }, birth: { _ in 1 })
        let hub = AgentHub(defaults: defaults, tracker: tracker)
        defer { hub.stop() }
        var events: [NotchEvent] = []
        hub.chime = {}
        hub.isFrontmost = { _ in false }
        hub.onEvent = { events.append($0) }
        hub.receive(.init(provider: .codex, session: "a", event: "UserPromptSubmit", at: now - 90, owner: 9,
                          application: "com.apple.Terminal", project: "acme", title: "Private plan"))
        hub.receive(.init(provider: .codex, session: "a", event: "PermissionRequest", at: now, owner: 9, tool: "Bash"))
        now += 0.31
        tracker.tick()
        now += 0.1
        tracker.tick()
        #expect(events.last?.title == "acme" && hub.alertRows.first?.title == nil)
        hub.receive(.init(provider: .codex, session: "a", event: "Stop", at: now, owner: 9))
        #expect(events.last?.kind == .agentFinished && events.last?.title == "acme")
    }
}
