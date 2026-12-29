import ArriveIPC
import Foundation
import Testing
@testable import Arrive

/// Which conversation a click leads to, and what Arrive says where a tool has
/// no way to open one.
@MainActor
struct AgentPlaceTests {
    private func row(_ provider: AgentProvider, _ application: String?, session: String = UUID().uuidString.lowercased(),
                     title: String? = "Fix the login", tty: String? = nil, conversation: String? = nil) -> AgentRow {
        AgentRow(id: provider.rawValue + ":" + session, provider: provider, session: session, project: "Example", title: title,
                 detail: "Working", state: .working, since: .now, owner: 42, application: application, tty: tty,
                 applicationPID: 108, conversation: conversation)
    }

    @Test func aRowSaysWhenAClickCanOnlyOpenTheApp() {
        let made = "local_00000000-1111-4222-8333-444444444444"
        #expect(row(.codex, "com.openai.codex").opensOnly == nil)
        #expect(row(.claude, "com.anthropic.claudefordesktop", conversation: made).opensOnly == nil)
        #expect(row(.antigravity, "com.apple.Terminal", tty: "/dev/ttys001").opensOnly == nil)
        #expect(row(.claude, "com.anthropic.claudefordesktop").opensOnly == "Claude")
        #expect(row(.antigravity, "com.google.antigravity").opensOnly == "Antigravity")
        #expect(row(.antigravity, "com.google.antigravity-ide").opensOnly == "Antigravity IDE")
        #expect(row(.zcode, "dev.zcode.app").opensOnly == "ZCode")
        #expect(row(.opencode, "ai.opencode.desktop").opensOnly == "OpenCode")
        #expect(row(.claude, nil).opensOnly == "its app")
        var gone = row(.antigravity, nil)
        gone.applicationPID = nil
        #expect(gone.opensOnly == nil)
    }

    @Test func theLineAndVoiceOverSayIt() {
        func line(_ row: AgentRow, compact: Bool) -> AgentLine { AgentLine(row: row, now: .now, compact: compact) { _ in } }
        let app = row(.antigravity, "com.google.antigravity"), exact = row(.codex, "com.openai.codex")
        #expect(line(app, compact: true).detail == "Opens Antigravity · Working · Example")
        #expect(line(row(.claude, nil), compact: true).detail == "Opens its app · Claude · Working · Example")
        #expect(line(app, compact: false).detail == "Antigravity · Working · Example")
        #expect(line(app, compact: true).description.hasSuffix(", opens Antigravity, not this chat"))
        #expect(line(exact, compact: true).detail == "Codex · Working · Example")
        #expect(!line(exact, compact: true).description.contains("not this chat"))
    }

    /// A works, B was opened last. Every row keeps its own chat,
    /// also after a helper of A and a later message of B.
    @Test func severalChatsOfOneToolKeepTheirOwnTarget() async throws {
        let suite = "AgentPlace-" + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude", "antigravity"], forKey: "agentProviders")
        let hub = AgentHub(defaults: defaults)
        defer { hub.stop() }
        hub.isFrontmost = { _ in false }
        var links: [String?] = [], said: [NotchEvent] = []
        hub.jump = { links.append($0.link?.absoluteString); return true }
        hub.onEvent = { said.append($0) }
        let a = "00000000-0000-7000-8000-00000000000a", b = "00000000-0000-7000-8000-00000000000b"
        let chatA = "local_00000000-1111-4222-8333-444444444444", chatB = "local_00000000-1111-4222-8333-555555555555"
        let start = Date()
        func send(_ provider: AgentProvider, _ session: String, _ app: String, _ after: Double, event: String = "UserPromptSubmit",
                  helper: String? = nil, conversation: String? = nil) {
            hub.receive(.init(provider: provider, session: session, event: event, at: start - 5 + after, application: app,
                              project: "Example", helper: helper, applicationPID: 108, conversation: conversation))
        }
        send(.codex, a, "com.openai.codex", 0)
        send(.codex, b, "com.openai.codex", 0.1)
        send(.codex, a, "com.openai.codex", 0.2, event: "SubagentStart", helper: b)
        send(.claude, "s1", "com.anthropic.claudefordesktop", 0.3, conversation: chatA)
        send(.claude, "s2", "com.anthropic.claudefordesktop", 0.4, conversation: chatB)
        send(.antigravity, a, "com.google.antigravity", 0.5)
        for id in ["codex:" + a, "codex:" + b, "claude:s1", "claude:s2"] { #expect(hub.open(id)) }
        #expect(links == ["codex://threads/" + a, "codex://threads/" + b,
                          "claude://claude.ai/epitaxy/" + chatA, "claude://claude.ai/epitaxy/" + chatB])
        #expect(said.filter { $0.kind == .find }.isEmpty)
        #expect(hub.open("antigravity:" + a))
        #expect(links.last == .some(nil))
        for _ in 0..<100 where said.last?.kind != .find { try await Task.sleep(for: .milliseconds(5)) }
        #expect(said.last?.kind == .find)
    }

    /// The order Codex 0.180 really sends, recorded with a made-up model. Before
    /// it decides who answers, it sends the same PermissionRequest either way.
    /// Its reviewer sends nothing, so every ID is the visible chat's.
    @MainActor private final class Reviewed {
        var time = Date(timeIntervalSince1970: 1_800_000_000), front = false, alerts = 0, turn = 0
        var tracker: AgentTracker!

        init() {
            tracker = AgentTracker(automatic: false, now: { [unowned self] in time }, birth: { _ in 1 }, children: { _ in [] }, list: { _, _ in })
            tracker.isInFront = { [unowned self] _ in front }
            tracker.onAttention = { [unowned self] _, _ in alerts += 1 }
        }
        func pass(_ seconds: Double) { time += seconds; tracker.tick() }
        func send(_ event: String, tool: String? = nil, request: String? = nil) {
            tracker.receive(.init(provider: .codex, session: "a", event: event, at: time, owner: 44, application: "com.openai.codex",
                                  project: "Example", tool: tool, request: request, turn: "t\(turn)", applicationPID: 108), isFrontmost: { [unowned self] _ in front })
        }
        func ask(_ call: String) {
            send("PreToolUse", tool: "Bash", request: call)
            pass(0.06)
            send("PermissionRequest", tool: "Bash")
        }
        func answered(_ call: String) { send("PostToolUse", tool: "Bash", request: call) }
        func review(_ call: String, _ seconds: Double = 5) { ask(call); pass(seconds); pass(0.1) }
        var state: AgentState? { tracker.rows.first?.state }
        var sign: WorkSign? { WorkSign(tracker.rows) }
    }

    @Test func codexAnsweringItselfIsNotNeedsYou() {
        let codex = Reviewed()
        codex.send("UserPromptSubmit")
        // Nobody can know it the first time.
        codex.review("1")
        #expect(codex.state == .waiting && codex.alerts == 1)
        codex.answered("1")
        #expect(codex.sign?.count == 1)
        // It was answered without anybody going to Codex. So can these be.
        for n in 2...6 {
            codex.review("\(n)", n == 6 ? 36 : 5)
            #expect(codex.state == .working && codex.sign?.count == 1 && codex.alerts == 1)
            codex.answered("\(n)")
        }
        // Also in the next turn, long after this one's row has gone.
        codex.send("Stop")
        #expect(codex.sign == nil)
        codex.pass(3_601)
        #expect(codex.tracker.rows.isEmpty)
        codex.turn = 1
        codex.send("UserPromptSubmit")
        codex.review("7")
        #expect(codex.state == .working && codex.alerts == 1)
    }

    @Test func aRequestThatNeedsAPersonStillCalls() {
        let codex = Reviewed()
        codex.send("UserPromptSubmit")
        codex.review("1")
        codex.answered("1")
        // A question is never answered by the reviewer.
        codex.send("PreToolUse", tool: "request_user_input", request: "q")
        codex.pass(0.31); codex.pass(0.1)
        #expect(codex.state == .waiting && codex.alerts == 2)
        codex.send("PostToolUse", tool: "request_user_input", request: "q")
        // No review here ever took longer than 37 seconds.
        codex.review("2", 45)
        #expect(codex.state == .waiting && codex.alerts == 3)
    }

    @Test func somebodyWhoWentToCodexMayHaveAnswered() {
        for visit in ["before", "between", "still there"] {
            let codex = Reviewed()
            codex.send("UserPromptSubmit")
            codex.front = visit == "before"
            codex.ask("1")
            codex.pass(2)
            codex.front = visit != "before"
            if visit != "still there" {
                codex.tracker.hostLeftForeground { _ in true }
                codex.front = false
            }
            codex.pass(2)
            codex.answered("1")
            codex.front = false
            codex.pass(5)
            let alerts = codex.alerts
            codex.review("2")
            #expect(codex.state == .waiting && codex.alerts == alerts + 1, "\(visit)")
        }
    }

    @Test func theNotchNamesTheChatToLookFor() throws {
        let event = try #require(NotchEvent(lookFor: row(.antigravity, "com.google.antigravity")))
        #expect(event.title == "Fix the login" && event.subtitle == "Choose this chat in Antigravity")
        #expect(event.agentID == nil && event.pill == nil && event.hold == 5 && event.important)
        // Nothing to look for without a name, and nowhere without an app.
        var nameless = AgentRow(id: "x", provider: .antigravity, session: "x", project: nil, title: nil, detail: "Working",
                                state: .working, since: .now, owner: 42, application: "com.google.antigravity", tty: nil)
        nameless.applicationPID = 108
        #expect(NotchEvent(lookFor: nameless) == nil && NotchEvent(lookFor: row(.claude, nil)) == nil)
        #expect(NotchEvent(lookFor: row(.codex, "com.openai.codex")) == nil)
    }
}
