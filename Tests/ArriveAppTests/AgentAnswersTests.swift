import AppKit
import ArriveIPC
import Foundation
import SwiftUI
import Testing
@testable import Arrive

@MainActor @Suite(.serialized) final class AgentAnswersTests {
    private var time: TimeInterval = 100
    private var clock = Date()
    private var tracker: AgentTracker?
    private var sent: [(UUID, Bool)] = []
    private var dropped: [UUID] = []
    private var listing: [String: ClaudeStatus]?
    private lazy var answers: AgentAnswers = {
        let answers = AgentAnswers(now: { [unowned self] in self.time })
        answers.send = { [unowned self] id, allow in self.sent.append((id, allow)); return true }
        answers.dismiss = { [unowned self] id in self.dropped.append(id) }
        return answers
    }()

    private func ask(_ command: String = "npm install", session: String = "s-1") -> AgentAsk {
        AgentAsk(provider: .claude, session: session, tool: "Bash",
                 fields: [.init(name: "command", value: command)])
    }

    /// Stands in for a card that shows every pending request in full.
    private func press(_ id: UUID, allow: Bool) -> Bool {
        answers.pending.forEach { answers.show($0.id, whole: true) }
        return answers.answer(id, allow: allow)
    }

    @Test func aClickCountsOnceAndNotInTheFirstHalfSecond() {
        let first = ask()
        answers.add(first)
        #expect(!press(first.id, allow: true))
        time += 0.49
        #expect(!press(first.id, allow: true))
        #expect(sent.isEmpty && answers.pending == [first])
        time += 0.02
        #expect(press(first.id, allow: false))
        #expect(!press(first.id, allow: true))
        #expect(sent.count == 1 && sent[0] == (first.id, false) && answers.pending.isEmpty)
    }

    /// The card under the pointer can change just before a click.
    @Test func anythingThatMovesTheCardsStartsTheWaitAgain() {
        let first = ask("one"), second = ask("two")
        answers.add(first)
        time += 1
        answers.add(second)
        #expect(!press(first.id, allow: true))
        time += 1
        answers.end(first.id)
        #expect(!press(second.id, allow: true), "the second card just moved up")
        time += 1
        answers.hold()
        #expect(!press(second.id, allow: true))
        time += 1
        #expect(!press(first.id, allow: true), "it was answered in Claude")
        #expect(press(second.id, allow: true))
        #expect(sent.map(\.0) == [second.id])
    }

    @Test func nothingIsSentWhenRequestsEnd() {
        let first = ask()
        answers.add(first)
        answers.add(first)
        #expect(answers.pending.count == 1)
        answers.clear()
        time += 1
        #expect(!press(first.id, allow: true))
        #expect(answers.pending.isEmpty && sent.isEmpty)
    }

    @Test func hiddenAndReorderingCharactersAreShown() {
        #expect(AnswerText.visible("npm install\n\tnext é 你好 👍") == "npm install\n\tnext é 你好 👍")
        for (raw, shown) in [("a\u{202e}b", "a⟨U+202E⟩b"), ("a\u{200b}b", "a⟨U+200B⟩b"), ("rm\u{a0}x", "rm⟨U+00A0⟩x"),
                             ("a\u{1b}[8mb", "a⟨U+001B⟩[8mb"), ("a\rb", "a⟨U+000D⟩b"), ("a\r\nb", "a⟨U+000D⟩\nb"),
                             ("a\u{2028}b", "a⟨U+2028⟩b"), ("a\u{e0041}b", "a⟨U+E0041⟩b"), ("a\u{3164}b", "a⟨U+3164⟩b"),
                             ("a\u{fe0f}b", "a⟨U+FE0F⟩b"), ("a\u{0}b", "a⟨U+0000⟩b"), ("a\u{2066}b\u{2069}", "a⟨U+2066⟩b⟨U+2069⟩")] {
            #expect(AnswerText.visible(raw) == shown)
        }
        // Letters that run right to left would swap the parts around them.
        #expect(AnswerText.visible("a \u{5d0}/\u{627}") == "a ⟨U+05D0⟩/⟨U+0627⟩")
        // Nobody can write our mark to make a hidden character look harmless.
        #expect(AnswerText.visible("⟨U+0041⟩") == "⟨U+27E8⟩U+0041⟨U+27E9⟩")
    }

    // MARK: Hub

    private func hub(_ run: (AgentHub, UserDefaults, @escaping (String, String) -> Void) throws -> Void) throws {
        let suite = "ArriveAnswers-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude"], forKey: "agentProviders")
        defaults.set(["claude"], forKey: "agentAnswerProviders")
        let tracker = AgentTracker(automatic: false, now: { [unowned self] in self.clock }, birth: { _ in 7 },
                                   children: { _ in [] }, list: { [unowned self] _, reply in reply(self.listing) })
        self.tracker = tracker
        let hub = AgentHub(defaults: defaults, tracker: tracker, answers: answers)
        hub.jump = { _ in true }
        defer { hub.stop() }
        try run(hub, defaults) { [unowned self] event, session in
            hub.receive(AgentPacket(provider: .claude, session: session, event: event, at: self.clock, owner: 45,
                                    project: "acme", tool: "Bash", applicationPID: 91))
        }
    }

    @Test func offByDefaultAndPerAgent() throws {
        let suite = "ArriveAnswers-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude", "codex"], forKey: "agentProviders")
        let off = AgentHub(defaults: defaults, answers: answers)
        off.asked(ask())
        #expect(off.answering.isEmpty && answers.pending.isEmpty)
        off.stop()
        defaults.set(["claude", "codex"], forKey: "agentAnswerProviders")
        #expect(AgentHub(defaults: defaults).answering == [.claude])
        defaults.set(["codex"], forKey: "agentProviders")
        #expect(AgentHub(defaults: defaults).answering.isEmpty, "a disconnected agent can't be answered")
    }

    @Test func theRowSaysWhatCanBeAnsweredHere() throws {
        try hub { hub, _, event in
            event("UserPromptSubmit", "s-1")
            event("UserPromptSubmit", "s-2")
            hub.asked(ask())
            #expect(hub.rows.filter(\.canAnswer).map(\.session) == ["s-1"])
            let row = try #require(hub.rows.first { $0.canAnswer })
            #expect(hub.canAnswer(row.id))
            time += 1
            let id = try #require(hub.answers.pending.first?.id)
            #expect(press(id, allow: true))
            #expect(!hub.rows.contains { $0.canAnswer })
        }
    }

    @Test func alertOffersToAnswerInsteadOfOpening() throws {
        let row = AgentRow(id: "claude:s-1", provider: .claude, session: "s-1", project: "acme", detail: "Wants to run a command",
                           state: .waiting, since: .now, owner: 45, application: nil, tty: nil)
        #expect(NotchEvent(waiting: [row])?.pill == nil)
        var open = row
        open.applicationPID = 91
        #expect(NotchEvent(waiting: [open])?.pill == "Open")
        open.canAnswer = true
        #expect(NotchEvent(waiting: [open])?.pill == "Answer")
    }

    @Test func answeringClearsTheMarkUnlessAnotherRequestWaits() throws {
        try hub { hub, _, event in
            event("UserPromptSubmit", "s-1")
            event("PermissionRequest", "s-1")
            clock += 0.4
            tracker?.tick()
            #expect(hub.waiting.count == 1)
            let first = ask("one"), second = ask("two")
            hub.asked(first)
            hub.asked(second)
            time += 1
            #expect(press(first.id, allow: true))
            #expect(hub.waiting.count == 1, "the second one still needs an answer")
            time += 1
            #expect(press(second.id, allow: true))
            #expect(hub.waiting.isEmpty)
        }
    }

    @Test func stoppingArriveDropsRequestsWithoutAnswering() throws {
        try hub { hub, _, _ in
            hub.asked(ask())
            hub.stop()
            time += 1
            #expect(answers.pending.isEmpty && sent.isEmpty)
            hub.asked(ask())
            #expect(answers.pending.isEmpty)
        }
    }

    // MARK: Claude moved on

    /// Claude keeps the hook waiting after "Yes" in its own window.
    @Test func aRequestAllowedInClaudeLosesItsCard() throws {
        try hub { hub, _, event in
            event("UserPromptSubmit", "s-1")
            event("PermissionRequest", "s-1")
            let first = ask()
            hub.asked(first)
            event("PermissionRequest", "s-2")
            #expect(answers.pending == [first])
            clock += 1
            event("PostToolUse", "s-1")
            #expect(answers.pending.isEmpty && dropped == [first.id])
            time += 1
            #expect(!press(first.id, allow: true) && sent.isEmpty)
        }
    }

    /// A long command reports nothing until it ends. Claude's list knows.
    @Test func aLongCommandAllowedInClaudeLosesItsCard() throws {
        try hub { hub, _, event in
            event("UserPromptSubmit", "s-1")
            event("PermissionRequest", "s-1")
            let first = ask()
            hub.asked(first)
            listing = try ClaudeStatus.parse(Data(#"[{"sessionId":"s-1","status":"waiting","waitingFor":"permission prompt"}]"#.utf8))
            clock += 1.5
            tracker?.tick()
            #expect(answers.pending == [first])
            listing = try ClaudeStatus.parse(Data(#"[{"sessionId":"s-1","status":"busy"}]"#.utf8))
            clock += 2.1
            tracker?.tick()
            #expect(answers.pending.isEmpty && dropped == [first.id])
        }
    }

    @Test func aLaterRequestReplacesTheCardOfTheSameChat() {
        let old = ask("one"), other = ask("other", session: "s-2"), new = ask("two"), beside = ask("three")
        answers.add(old)
        answers.add(other)
        time += 1.5
        answers.add(new)
        #expect(answers.pending == [other, new] && dropped == [old.id])
        time += 0.2
        answers.add(beside)
        #expect(answers.pending == [other, new, beside], "asked together")
    }

    @Test func aRequestNobodyWaitsForGetsNoCard() async throws {
        let suite = "ArriveAnswers-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude"], forKey: "agentProviders")
        defaults.set(["claude"], forKey: "agentAnswerProviders")
        let hub = AgentHub(defaults: defaults, tracker: AgentTracker(automatic: false, list: { _, reply in reply(nil) }), answers: answers)
        defer { hub.stop() }
        let lost = ask()
        hub.asked(lost)
        for _ in 0..<150 where !answers.pending.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(answers.pending.isEmpty && dropped == [lost.id])
    }

    // MARK: Card

    @Test func onlyARequestThatFitsCanBeAnswered() throws {
        for (command, fits) in [("npm install", true), ((1...60).map { "echo \($0)" }.joined(separator: "\n"), false),
                                ("true" + String(repeating: "\n", count: 80) + "rm -rf ~", false)] {
            let sample = ask(command)
            answers.add(sample)
            let host = NSHostingView(rootView: AnswerCard(ask: sample, row: nil, answers: answers, open: { _ in }).frame(width: 328))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 328, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            RunLoop.main.run(until: .now + 0.1)
            time += 1
            #expect(answers.answer(sample.id, allow: true) == fits)
            time += 1
        }
    }

    /// Through the window, as a hand would. Keys must do nothing.
    @Test func onlyAClickOnAButtonAnswers() throws {
        let sample = ask()
        answers.add(sample)
        let host = NSHostingView(rootView: AnswerCard(ask: sample, row: nil, answers: answers, open: { _ in }).frame(width: 328))
        let window = FloatingPanel(shadow: false)
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView = host
        for _ in 0..<3 { window.setContentSize(host.fittingSize); RunLoop.main.run(until: .now + 0.05) }
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderFrontRegardless()
        RunLoop.main.run(until: .now + 0.05)
        func click(_ x: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 25), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
                RunLoop.main.run(until: .now + 0.02)
            }
        }
        try click(240)
        #expect(sent.isEmpty, "too early")
        time += 1
        for (key, code) in [("\r", UInt16(36)), (" ", 49), ("\u{1b}", 53), ("\t", 48)] {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                    isARepeat: false, keyCode: code)))
            }
        }
        #expect(sent.isEmpty && answers.pending == [sample])
        try click(240)
        #expect(sent.count == 1 && sent.first.map { $0 == (sample.id, true) } == true)
        try click(240)
        #expect(sent.count == 1)
    }

    @Test func thePanelShowsTheCardInsteadOfTheRow() throws {
        let sample = try RequestPanel()
        defer { sample.close() }
        for name in RequestPanel.requests.keys.sorted() {
            sample.show(name)
            #expect(sample.model.agents.answers.pending.count == 1)
            for dark in [false, true] {
                let host = NSHostingView(rootView: sample.panel(solid: true).environment(\.colorScheme, dark ? .dark : .light))
                let window = FloatingPanel(shadow: false)
                sample.settle(host, window, dark: dark)
                defer { window.contentView = nil }
                #expect(host.fittingSize.height < 500, "\(name)")
            }
        }
    }
}

/// The real panel, with made-up requests.
@MainActor final class RequestPanel {
    static let requests: [String: (String, [AgentAsk.Field])] = [
        "short": ("Bash", [.init(name: "command", value: "python3 -m pytest acme/reports -q && git add -A"),
                           .init(name: "description", value: "Run the report tests")]),
        "long": ("Bash", [.init(name: "command", value: (1...60).map { "echo \"step \($0)\" >> build.log" }.joined(separator: "\n"))]),
        "hidden": ("Bash", [.init(name: "command", value: "echo safe \u{202e}gpj.fr- mr")]),
        "edit": ("Edit", [.init(name: "file_path", value: "~/Documents/acme/reports/weekly.py"),
                          .init(name: "old_string", value: "return None"), .init(name: "new_string", value: "return labels")])]
    let model: HubModel
    private let defaults: UserDefaults
    private let suite = "ArriveAnswers-" + UUID().uuidString
    private let now = Date()

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        for key in ["agentProviders", "agentAnswerProviders"] { defaults.set(["claude"], forKey: key) }
        model = HubModel(defaults: defaults)
        model.agents.chime = {}
        for (session, title, event) in [("s-1", "Fix the empty report", "PermissionRequest"), ("s-2", "Check the latest build", "PreToolUse")] {
            model.agents.receive(AgentPacket(provider: .claude, session: session, event: "UserPromptSubmit", at: now.addingTimeInterval(-70),
                                             owner: getpid(), application: "com.apple.Terminal", project: "acme", title: title))
            model.agents.receive(AgentPacket(provider: .claude, session: session, event: event, at: now.addingTimeInterval(-1), owner: getpid(), tool: "Bash"))
        }
    }

    func show(_ name: String) {
        guard let (tool, fields) = Self.requests[name] else { return }
        model.agents.answers.clear()
        model.agents.asked(AgentAsk(provider: .claude, session: "s-1", tool: tool, fields: fields + [.init(name: "in folder", value: "~/Documents/acme")]))
    }

    func panel(solid: Bool) -> ActivityPanel {
        ActivityPanel(model: model, limit: CGSize(width: 360, height: 700), close: {}, solid: solid,
                      glass: solid ? nil : GlassLook(tint: GlassLook.tint), snapshotDate: now)
    }

    /// The card measures itself first, then the panel grows.
    func settle(_ host: NSView, _ window: NSPanel, dark: Bool) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        for _ in 0..<3 {
            window.setContentSize(host.fittingSize)
            RunLoop.main.run(until: .now + 0.05)
        }
    }

    func close() {
        model.stop()
        defaults.removePersistentDomain(forName: suite)
    }
}
