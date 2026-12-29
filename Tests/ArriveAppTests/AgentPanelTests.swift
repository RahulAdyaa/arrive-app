import AppKit
import ArriveIPC
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor
struct AgentPanelTests {
    private func profile(_ providers: [String] = ["codex", "claude"],
                         run: (UserDefaults) throws -> Void) throws {
        _ = NSApplication.shared
        let suite = "ArriveAgentPanel-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(providers, forKey: "agentProviders")
        try run(defaults)
    }

    @Test func noDefaultConnectionAndNoPersistentSessionData() throws {
        try profile([]) { defaults in
            let model = HubModel(defaults: defaults)
            defer { model.stop() }
            let hub = model.agents
            let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
            model.paths = try HubPaths(directory: root)
            defer { model.paths = nil; try? FileManager.default.removeItem(at: root) }
            let setup = NSHostingView(rootView: AgentSettings(model: model, found: [.claude, .codex, .zcode, .opencode])
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = FloatingPanel(shadow: false)
            window.appearance = NSAppearance(named: .aqua)
            setup.appearance = window.appearance
            let size = setup.fittingSize
            #expect(size.width == 432 && size.height < 550)
            window.setContentSize(size)
            window.contentView = setup
            defer { window.contentView = nil }
            try capture(setup, "setup")
            #expect(hub.sounds && hub.titles && hub.enabled.isEmpty)
            #expect(NSSound(named: "Pop") != nil)
            #expect(!model.emptyDescription.contains("Agents"))
            hub.receive(.init(provider: .claude, session: "test", event: "UserPromptSubmit"))
            #expect(hub.rows.isEmpty)
            #expect(hub.status(.claude) == "Off")
            hub.toggleSounds()
            hub.toggleTitles()
            let again = AgentHub(defaults: defaults)
            #expect(!again.sounds && !again.titles)
            again.stop()
        }
    }

    @Test func concurrentCodexWaitsChimeOnceAndNeverRestretchAtFiveMinutes() throws {
        try profile { defaults in
            final class Clock { var now = Date() }
            let clock = Clock()
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 42 })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var chimes = 0, events: [NotchEvent] = [], jumps: [String] = []
            hub.chime = { chimes += 1 }
            hub.onEvent = { events.append($0) }
            hub.isFrontmost = { _ in false }
            hub.lastInput = { .distantPast }
            hub.jump = { jumps.append($0.session); return true }
            @MainActor func send(_ session: String, _ event: String) {
                hub.receive(.init(provider: .codex, session: session, event: event, at: clock.now,
                                  owner: 98, application: "com.apple.Terminal", project: "Example",
                                  tool: "request_user_input"))
            }
            @MainActor func advance(_ seconds: Double) { clock.now.addTimeInterval(seconds); tracker.tick() }
            #expect(!hub.status(.codex).contains("Connected"))
            send("first", "PreToolUse")
            advance(0.03)
            send("second", "PreToolUse")
            advance(0.32)
            advance(0.1)
            #expect(hub.status(.codex) == "Connected · Terminal")
            #expect(!hub.status(.claude).contains("Connected"))
            #expect(chimes == 1 && events.count == 1)
            let grouped = try #require(events.first)
            #expect(grouped.hold == 5 && grouped.title == "2 agents need you")
            let hover = NotchHover()
            hover.updateAttention(grouped, announce: true)
            #expect(hover.event == grouped)
            advance(301)
            #expect(chimes == 1 && events.count == 1 && hub.waiting.count == 2)
            let first = try #require(grouped.agentID)
            #expect(hub.open(first, waitingOnly: true))
            #expect(jumps == ["first"])
            #expect(hub.waiting.map(\.session) == ["second"])
            #expect(!hub.open(first, waitingOnly: true))
            send("first", "PostToolUse")
            #expect(!hub.open(first, waitingOnly: true))
            hover.updateAttention(NotchEvent(waiting: hub.waiting))
            #expect(hover.event?.agentID != first && hover.event?.title == "Example" && hover.event?.provider == .codex)
            send("second", "PostToolUse")
            hover.updateAttention(NotchEvent(waiting: hub.waiting))
            #expect(hover.state == .compact)
            send("first", "Stop")
            #expect(events.last?.kind == .agentFinished && events.last?.hold == 3)
            #expect(chimes == 1)
            hub.toggleSounds()
            send("third", "PreToolUse")
            advance(0.31)
            advance(0.1)
            #expect(events.count == 3 && chimes == 1)
            tracker.disconnect(.codex)
            #expect(!hub.open(first))
        }
    }

    @Test func aReminderCannotStretchOrRetargetAnOlderWaitThatWasSeen() throws {
        try profile { defaults in
            final class Clock { var now = Date() }
            let clock = Clock()
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 },
                                       list: { _, reply in reply(nil) })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var events: [NotchEvent] = [], inCodex = false
            hub.chime = {}
            hub.isFrontmost = { inCodex && $0.provider == .codex }
            hub.lastInput = { clock.now }
            hub.onEvent = { events.append($0) }
            @MainActor func advance(_ duration: Double) {
                clock.now.addTimeInterval(duration)
                tracker.tick()
            }
            for provider in [AgentProvider.codex, .claude] {
                hub.receive(.init(provider: provider, session: "A", event: "PermissionRequest", at: clock.now,
                                  owner: 91, application: "com.apple.Terminal", tool: "Bash"))
                advance(0.31)
                advance(0.1)
            }
            #expect(events.last?.title == "2 agents need you")
            inCodex = true
            advance(1)
            inCodex = false
            advance(301)
            #expect(events.count == 3 && events.last?.agentID == "claude:A")
            #expect(hub.alertRows.map(\.id) == ["claude:A"])
            hub.receive(.init(provider: .claude, session: "A", event: "Stop", at: clock.now, owner: 91))
            #expect(hub.waiting.map(\.id) == ["codex:A"] && hub.alertRows.isEmpty)
        }
    }

    @Test func foregroundSuppressionFollowsTheRequestThatJustArrived() throws {
        try profile { defaults in
            final class Clock { var now = Date() }
            let clock = Clock()
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 42 })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var chimes = 0, events: [NotchEvent] = []
            hub.isFrontmost = { $0.applicationPID == 32 }
            hub.chime = { chimes += 1 }
            hub.onEvent = { events.append($0) }
            @MainActor func request(_ session: String, host: Int32) {
                hub.receive(.init(provider: .codex, session: session, event: "PreToolUse", at: clock.now,
                                  owner: 98, application: "com.apple.Terminal", project: "Example",
                                  tool: "request_user_input", applicationPID: host))
                clock.now.addTimeInterval(0.31)
                tracker.tick()
                clock.now.addTimeInterval(0.1)
                tracker.tick()
            }
            request("front", host: 32)
            #expect(hub.waiting.count == 1 && hub.alertRows.isEmpty)
            #expect(events.isEmpty && chimes == 0)
            request("behind", host: 33)
            #expect(events.count == 1 && events.first?.agentID == "codex:behind" && chimes == 1)
            request("another-front", host: 32)
            #expect(hub.waiting.count == 3 && hub.alertRows.count == 1)
            #expect(events.count == 1 && chimes == 1)
            hub.toggleTitles()
            #expect(hub.rows.first?.applicationPID == 32)
        }
    }

    @Test func repeatedCodexPermissionRestartsTheCardAndSoundAfterOneSecond() async throws {
        final class Clock { var now = Date() }
        let clock = Clock()
        let suite = "ArriveCodexAlerts-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex"], forKey: "agentProviders")
        let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 })
        let hub = AgentHub(defaults: defaults, tracker: tracker)
        defer { hub.stop() }
        var sounds = 0, cards = 0
        hub.isFrontmost = { _ in false }
        hub.chime = { sounds += 1 }
        hub.onEvent = { if $0.kind == .agent { cards += 1 } }
        @MainActor func request() {
            hub.receive(.init(provider: .codex, session: "main", event: "PermissionRequest", at: clock.now,
                              owner: 41, application: "com.openai.codex", tool: "exec_command"))
            clock.now.addTimeInterval(0.31)
            tracker.tick()
            clock.now.addTimeInterval(0.09)
            tracker.tick()
        }
        request()
        request()
        #expect(cards == 1 && sounds == 1)
        // The hub coalesces sounds on a separate 300 ms monotonic clock.
        try await Task.sleep(for: .milliseconds(330))
        clock.now.addTimeInterval(0.25)
        request()
        #expect(cards == 2 && sounds == 2)
    }

    @Test(arguments: [true, false])
    func codexOwnAndParallelToolStartsCannotClearTheFirstSecond(stillInFront: Bool) throws {
        try profile(["codex"]) { defaults in
            final class Clock { var now = Date(timeIntervalSinceReferenceDate: 1000) }
            let clock = Clock(), start = clock.now
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            hub.chime = {}
            var foreground = true
            hub.isFrontmost = { _ in foreground }
            @MainActor func send(_ at: Double, request: String? = nil) {
                clock.now = start + at
                hub.receive(.init(provider: .codex, session: "main",
                                  event: request == nil ? "PermissionRequest" : "PreToolUse", at: clock.now,
                                  owner: 41, application: "com.openai.codex",
                                  tool: at < 0.1 ? "exec_command" : "Read", request: request,
                                  turn: "turn", applicationPID: 42))
            }
            send(0)
            if !stillInFront {
                clock.now = start + 0.002
                hub.hostLeftForeground(pid: 42, bundle: "com.openai.codex", launched: start - 60)
                foreground = false
            }
            send(0.005, request: "own")
            send(0.2, request: "parallel")
            clock.now = start + 0.31
            tracker.tick()
            #expect(hub.waiting.first?.since == start)
            send(1, request: "boundary")
            #expect(hub.waiting.first?.since == start)
            send(1.1, request: "later")
            #expect(hub.waiting.isEmpty)
        }
    }

    /// The mark stays while nobody has been to the agent's app.
    @Test(arguments: [true, false])
    func aRequestLosesItsMarkOnlyAfterAVisit(looked: Bool) throws {
        try profile(["gemini"]) { defaults in
            final class Clock { var now = Date() }
            let clock = Clock()
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var inFront = false
            hub.isFrontmost = { _ in inFront }
            hub.lastInput = { clock.now }
            hub.chime = {}
            hub.receive(.init(provider: .gemini, session: "main", event: "UserPromptSubmit", at: clock.now, owner: 41, applicationPID: 42))
            hub.receive(.init(provider: .gemini, session: "main", event: "Notification", at: clock.now, owner: 41,
                              reason: "permission_prompt", applicationPID: 42))
            clock.now += 10
            tracker.tick()
            hub.hostLeftForeground(pid: 43, bundle: nil, launched: clock.now - 60)
            if looked { inFront = true; tracker.tick(); inFront = false }
            else { hub.hostLeftForeground(pid: 43, bundle: nil, launched: nil) }
            clock.now += 125
            tracker.tick()
            #expect(hub.waiting.count == (looked ? 0 : 1) && tracker.rows.count == 1)
            // Leaving the right app counts too.
            hub.hostLeftForeground(pid: 42, bundle: nil, launched: clock.now - 600)
            clock.now += 125
            tracker.tick()
            #expect(hub.waiting.isEmpty && tracker.rows.first?.state == .quiet)
        }
    }

    @Test func codexNeedsAHostVisitAndLaterWorkInTheSameScope() throws {
        try profile(["codex"]) { defaults in
            final class Clock { var now = Date() }
            let clock = Clock()
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var inFront = false
            hub.isFrontmost = { _ in inFront }
            hub.chime = {}
            @MainActor func send(_ event: String, helper: String? = nil, request: String? = nil,
                                 offset: TimeInterval = 0) {
                hub.receive(.init(provider: .codex, session: "main", event: event, at: clock.now + offset,
                                  owner: 41, application: "com.openai.codex",
                                  tool: event == "PermissionRequest" ? "Bash" : "Read",
                                  helper: helper, request: request, turn: "turn", applicationPID: 42))
            }
            @MainActor func advance() { clock.now.addTimeInterval(0.4); tracker.tick() }
            @MainActor func leave(_ pid: Int32) {
                hub.hostLeftForeground(pid: pid, bundle: "com.openai.codex", launched: clock.now - 60)
            }
            leave(42) // Before the wait, so it cannot count.
            send("PermissionRequest")
            advance()
            leave(43)
            send("PreToolUse", request: "parallel")
            #expect(hub.waiting.count == 1)
            advance()
            leave(42)
            #expect(hub.waiting.count == 1)
            send("PreToolUse", helper: "child", request: "helper")
            send("PreToolUse", request: "delayed", offset: -0.05)
            #expect(hub.waiting.count == 1)
            advance()
            send("PreToolUse", request: "later")
            #expect(hub.waiting.isEmpty)

            // A new request starts with no memory of that earlier visit.
            send("PermissionRequest")
            advance()
            send("PreToolUse", request: "still-behind")
            #expect(hub.waiting.count == 1)
            inFront = true
            send("PreToolUse", request: "early")
            #expect(hub.waiting.count == 1)
            advance()
            advance()
            send("PreToolUse", request: "current")
            #expect(hub.waiting.isEmpty)
            send("PermissionRequest", request: "keyed")
            advance()
            send("PreToolUse", request: "unrelated")
            #expect(hub.waiting.count == 1)
            send("PostToolUse", request: "keyed")
            #expect(hub.waiting.isEmpty)
        }
    }

    @Test func codexOpenMustSucceedAndOnlyAcknowledgesTheCurrentRequest() throws {
        try profile { defaults in
            final class Clock { var now = Date() }
            let clock = Clock()
            let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 }, children: { _ in [] })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var events: [NotchEvent] = []
            hub.chime = {}
            hub.isFrontmost = { _ in false }
            hub.onEvent = { events.append($0) }
            @MainActor func advance(_ duration: TimeInterval) {
                clock.now.addTimeInterval(duration)
                tracker.tick()
            }
            @MainActor func request(_ id: String) {
                hub.receive(.init(provider: .codex, session: "A", event: "PermissionRequest", at: clock.now,
                                  owner: 91, application: "com.openai.codex", tool: "Bash", request: id))
                advance(0.31)
                advance(0.1)
            }
            request("first")
            let key = try #require(hub.waiting.first?.id)
            hub.jump = { _ in false }
            #expect(!hub.open(key) && hub.waiting.count == 1)
            hub.jump = { _ in true }
            #expect(hub.open(key, waitingOnly: true))
            #expect(hub.waiting.isEmpty && hub.rows.first?.detail == "Opened")
            request("first")
            advance(305)
            #expect(hub.waiting.isEmpty && events.count == 1)
            request("second")
            #expect(hub.waiting.count == 1 && events.count == 2)
            hub.receive(.init(provider: .codex, session: "A", event: "PostToolUse", at: clock.now,
                              owner: 91, tool: "Bash", request: "first"))
            #expect(hub.waiting.count == 1)
            advance(302)
            #expect(hub.waiting.count == 1 && events.count == 2)
        }
    }

    @Test func noHostOffersNoOpenAndClaudeOpenDoesNotAcknowledge() throws {
        try profile { defaults in
            let now = Date()
            let tracker = AgentTracker(automatic: false, now: { now }, birth: { _ in 1 },
                                       list: { _, reply in reply(nil) })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var calls = 0
            hub.jump = { _ in calls += 1; return true }
            hub.receive(.init(provider: .codex, session: "A", event: "PreToolUse", at: now - 1,
                              owner: 12, tty: "/dev/ttys003", tool: "request_user_input"))
            let tty = try #require(hub.waiting.first)
            #expect(!tty.canOpen && !hub.open(tty.id) && calls == 0)
            #expect(NotchEvent(waiting: [tty])?.pill == nil)
            #expect(NotchEvent(finished: tty).pill == nil)
            hub.receive(.init(provider: .claude, session: "B", event: "PermissionRequest", at: now - 0.5,
                              owner: 13, application: "com.apple.Terminal", tty: "/dev/ttys004"))
            let target = try #require(NotchEvent(waiting: hub.waiting)?.agentID)
            #expect(target == "claude:B")
            #expect(hub.open(target, waitingOnly: true) && calls == 1)
            #expect(hub.waiting.count == 2)
        }
    }

    @Test func eachClaudeRowAndItsOpenButtonLeadToItsOwnNewestConversation() throws {
        try profile { defaults in
            defaults.set(["claude", "codex"], forKey: "agentProviders")
            let start = Date()
            let tracker = AgentTracker(automatic: false, now: { start }, birth: { _ in 1 }, children: { _ in [] },
                                       list: { _, reply in reply(nil) })
            let hub = AgentHub(defaults: defaults, tracker: tracker)
            defer { hub.stop() }
            var opened: [String?] = []
            hub.isFrontmost = { _ in false }
            hub.jump = { opened.append($0.conversation); return true }
            func made(_ number: Int) -> String { "local_00000000-1111-4222-8333-44444444444\(number)" }
            @MainActor func send(_ session: String, _ event: String, _ age: Double, _ conversation: String?,
                                 application: String = "com.anthropic.claudefordesktop", owner: Int32) {
                hub.receive(.init(provider: .claude, session: session, event: event, at: start - age, owner: owner,
                                  application: application, project: "acme", applicationPID: 42, conversation: conversation))
            }
            // The first event may come from before the hook knew the ID.
            send("A", "UserPromptSubmit", 9, nil, owner: 11)
            #expect(hub.open("claude:A") && opened == [nil])
            send("A", "PreToolUse", 8, made(1), owner: 11)
            send("B", "UserPromptSubmit", 7, made(2), owner: 12)
            #expect(hub.open("claude:A") && hub.open("claude:B") && opened.suffix(2) == [made(1), made(2)])
            // A newer event wins. An older one that arrives late does not.
            send("A", "PostToolUse", 5, made(3), owner: 11)
            send("A", "PostToolUse", 6, made(4), owner: 11)
            #expect(hub.open("claude:A") && opened.last == made(3))
            // The Open button of a wait and the row take the same way.
            send("B", "PermissionRequest", 4, made(2), owner: 12)
            let target = try #require(NotchEvent(waiting: hub.waiting)?.agentID)
            #expect(hub.open(target, waitingOnly: true) && hub.open("claude:B") && opened.suffix(2) == [made(2), made(2)])
            // The same conversation, continued in Terminal.
            send("A", "Stop", 3, made(3), owner: 11)
            send("A", "UserPromptSubmit", 2, nil, application: "com.apple.Terminal", owner: 13)
            #expect(hub.open("claude:A") && opened.last == .some(nil))
            // After a restart of Arrive, the next hook brings the ID again.
            let next = AgentHub(defaults: defaults, tracker: AgentTracker(automatic: false, now: { start }, birth: { _ in 1 },
                                                                          children: { _ in [] }, list: { _, reply in reply(nil) }))
            defer { next.stop() }
            next.jump = { opened.append($0.conversation); return true }
            #expect(!next.open("claude:B"))
            next.receive(.init(provider: .claude, session: "B", event: "PreToolUse", at: start - 1, owner: 12,
                               application: "com.anthropic.claudefordesktop", applicationPID: 42, conversation: made(2)))
            #expect(next.open("claude:B") && opened.last == made(2))
        }
    }

    @Test func agentWaitSurvivesAlarmAndClearsWithoutAStaleOpenTarget() {
        let hover = NotchHover()
        let wait = NotchEvent(kind: .agent, title: "Codex", subtitle: "Has a question", agentID: "1")
        let ring = ClockRing(key: ActivityKey(source: "arrive.timer", id: "t"), headline: "Done", title: "Tea")
        hover.setRing(ring)
        hover.updateAttention(wait, announce: true)
        #expect(hover.event?.kind == .ring)
        hover.setRing(nil)
        #expect(hover.event == wait)
        hover.motionFinished()
        hover.advance()
        #expect(hover.state == .compact)
        hover.updateAttention(wait)
        #expect(hover.state == .compact)
        hover.updateAttention(wait, announce: true)
        hover.setRing(ring)
        hover.updateAttention(nil)
        hover.setRing(nil)
        #expect(hover.event == nil && hover.queue.isEmpty)
    }

    @Test func connectHookAndDisconnectInThrowawayHome() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
        let paths = try HubPaths(directory: root)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        let suite = "ArriveAgentBridge-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = ProcessInfo.processInfo.environment["ARRIVE_BUILD_DIR"] ?? ".build/debug"
        let cli = URL(fileURLWithPath: directory).appendingPathComponent("arrivectl").standardizedFileURL
        let hub = AgentHub(defaults: defaults, connection: AgentConnection(home: root, executable: cli))
        var chimes = 0, event: NotchEvent?
        hub.chime = { chimes += 1 }
        hub.isFrontmost = { _ in false }
        hub.onEvent = { event = $0 }
        hub.start(paths)
        defer { hub.stop() }
        let socket = root.appendingPathComponent("agt.sock").path
        #expect(!fm.fileExists(atPath: socket))
        hub.configure(.codex)
        for _ in 0..<100 where hub.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(hub.enabled.contains(.codex) && hub.issue == nil)
        #expect(fm.fileExists(atPath: socket))
        #expect(!hub.status(.codex).contains("Connected"))
        let proc = Process(), output = Pipe(), input = Pipe()
        proc.executableURL = root.appendingPathComponent("Library/Application Support/Arrive/arrivectl")
        proc.arguments = ["agent-hook", "codex"]
        proc.environment = ["ARRIVE_HOME": root.path, "HOME": root.path]
        proc.standardOutput = output
        proc.standardError = output
        proc.standardInput = input
        let start = ContinuousClock.now
        try proc.run()
        try input.fileHandleForWriting.write(contentsOf: Data(
            #"{"hook_event_name":"PreToolUse","session_id":"test","tool_name":"request_user_input"}"#.utf8))
        try input.fileHandleForWriting.close()
        for _ in 0..<150 where event == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(event?.kind == .agent && chimes == 1)
        #expect(hub.status(.codex).contains("Connected"))
        try #require(!proc.isRunning)
        #expect(proc.terminationStatus == 0)
        let data = try output.fileHandleForReading.readToEnd()
        #expect(data?.isEmpty != false)
        hub.configure(.codex)
        for _ in 0..<100 where hub.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(hub.enabled.isEmpty && hub.rows.isEmpty && !fm.fileExists(atPath: socket))
        #expect(hub.status(.codex) == "Off")
    }

    @Test func mixedWaitShowsPendingInputThenCompletionInsideTheCamera() throws {
        try profile { defaults in
            let model = HubModel(defaults: defaults)
            defer { model.stop() }
            let now = Date()
            let start = now.addingTimeInterval(-10)
            model.agents.chime = {}
            model.agents.receive(.init(provider: .codex, session: "alpha", event: "UserPromptSubmit",
                                       at: start, owner: getpid(), application: "com.apple.Terminal",
                                       project: "Arrive", title: "Review this change"))
            model.agents.receive(.init(provider: .codex, session: "alpha", event: "PermissionRequest",
                                       at: start, owner: getpid(), tool: "Bash"))
            let id = UUID().uuidString.lowercased()
            try model.accept(Activity(source: "cli", id: id, seq: 1, title: "Build", state: .running,
                                      startedAt: start, updatedAt: now))
            #expect(NotchPeek(model: model).waitTitle == "Wait for Both")
            try render(model, now, "both")
            model.waitForSelection()
            try model.accept(Activity(source: "cli", id: id, seq: 2, title: "Build", state: .succeeded,
                                      startedAt: start, updatedAt: now))
            let group = try #require(model.store.group)
            #expect(group.readyCount == 1 && !group.isSettled)
            #expect(NotchEvent(group: group, model: model).subtitle.contains("1 waiting"))
            try render(model, now, "waiting")
            model.agents.receive(.init(provider: .codex, session: "alpha", event: "Stop", at: now, owner: getpid()))
            #expect(model.store.group?.isReady == true)
            try render(model, now, "ready")
        }
    }

    @Test func usageSharesTheAgentFooterAndKeepsAlertsSilent() throws {
        try profile { defaults in
            defaults.set(true, forKey: "showMusic")
            let model = HubModel(defaults: defaults)
            defer { model.stop() }
            let hub = model.agents
            var chimes = 0
            var events = [NotchEvent]()
            model.onEvent = { events.append($0) }
            hub.chime = { chimes += 1 }
            let now = Date()
            let start = now - 45
            let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
            model.paths = try HubPaths(directory: root)
            defer { model.paths = nil; try? FileManager.default.removeItem(at: root) }
            for (id, title) in ["Review the download", "Check the latest build", "Run the tests"].enumerated() {
                hub.receive(.init(provider: id == 2 ? .claude : .codex, session: String(id), event: "UserPromptSubmit",
                                  at: start + Double(id), owner: getpid(), project: "Arrive", title: title))
            }
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                      title: "dataset.zip", state: .running, startedAt: start, updatedAt: now))
            model.setSong(MusicTrack(source: .appleMusic, title: "Evening Trains", artist: "North Window",
                                     isPlaying: true, canControl: true))
            // Drive synthetic samples directly. No Codex request on this fixture.
            hub.usage.setWorking(false)
            hub.usage.configure([.codex, .claude])
            hub.usage.receive(.codex, UsageSnapshot(fiveHour: UsageWindow(usedPercent: 62, resetsAt: now + 1300),
                                                      weekly: UsageWindow(usedPercent: 71, resetsAt: now + 86000)))
            hub.usage.receive(.claude, UsageSnapshot(fiveHour: UsageWindow(usedPercent: 35, resetsAt: now + 4300),
                                                       weekly: UsageWindow(usedPercent: 65, resetsAt: now + 86000)))
            let peek = NotchPeek(model: model)
            #expect(peek.usage.count == 2 && peek.extraAgents == 1 && peek.selection.count == 4)
            #expect(peek.usage[1].weekly == nil && peek.usage[1].detail.contains("as of"))
            #expect(peek.layout.usage && peek.height == 4 + 86 + 22 + 18 + 52 + 12)
            try render(model, now, "usage")
            model.waitForSelection()
            hub.usage.receive(.claude, UsageSnapshot(fiveHour: UsageWindow(usedPercent: 92, resetsAt: now + 4300),
                                                       weekly: UsageWindow(usedPercent: 89, resetsAt: now + 86000)))
            try render(model, now, "usage-group")
            let warning = try #require(events.first { $0.kind == .usage })
            #expect(chimes == 0 && events.filter { $0.kind == .usage }.count == 1)
            try render(model, now, "usage-warning", event: warning)
            let setup = NSHostingView(rootView: AgentSettings(model: model, found: [.claude, .codex, .zcode, .opencode])
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = FloatingPanel(shadow: false)
            window.appearance = NSAppearance(named: .aqua)
            window.setContentSize(setup.fittingSize)
            window.contentView = setup
            defer { window.contentView = nil }
            try capture(setup, "usage-setup")
            #expect(setup.fittingSize.width == 432)
            #expect(model.store.group?.readyCount == 0)
        }
    }

    @Test func attentionChipsAndHoverFitTheCamera() throws {
        try profile { defaults in
            defaults.set(true, forKey: "showMusic")
            let model = HubModel(defaults: defaults)
            defer { model.stop() }
            let now = Date()
            let hub = model.agents
            hub.chime = {}
            #expect(model.emptyDescription == "Agents, downloads, music and timers go live in your notch.")
            @MainActor func session(_ id: String, _ project: String, _ title: String, _ tool: String) {
                let provider: AgentProvider = id == "one" ? .codex : .claude
                let time = now.addingTimeInterval(id == "one" ? -128 : -70)
                hub.receive(.init(provider: provider, session: id, event: "UserPromptSubmit", at: time,
                                  owner: getpid(), application: "com.apple.Terminal", project: project, title: title))
                hub.receive(.init(provider: provider, session: id, event: id == "one" ? "PermissionRequest" : "PreToolUse",
                                  at: time, owner: getpid(), tool: tool))
            }
            session("one", "Arrive", "Build the app", "exec_command")
            let event = try #require(NotchEvent(waiting: hub.waiting))
            #expect(Summary(model).waitingCount == 1)
            try render(model, now, "one")
            session("two", "acme", "Fix the empty report", "Bash")
            session("three", "Arrive", "Review", "Read")
            try render(model, now, "three")
            session("four", "Prototype", "Review", "Edit")
            session("five", "An unusually long project folder name for testing",
                    "A deliberately long layout example that should truncate", "Edit")
            let peek = NotchPeek(model: model)
            #expect(peek.agents.count == 3 && peek.extraAgents == 2)
            #expect(peek.agents.first?.state == .waiting)
            try render(model, now, "five")
            try model.accept(Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1,
                                      title: "dataset.zip", state: .running,
                                      startedAt: now.addingTimeInterval(-45), updatedAt: now))
            model.setSong(MusicTrack(source: .appleMusic, title: "Evening Trains", artist: "North Window",
                                     isPlaying: true, canControl: true))
            try render(model, now, "mixed")
            for dark in [false, true] {
                let panel = ActivityPanel(model: model, limit: CGSize(width: 360, height: 700),
                                          close: {}, solid: true, snapshotDate: now)
                let host = NSHostingView(rootView: panel.dynamicTypeSize(.accessibility2)
                    .environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                #expect(size.width == 360 && size.height <= 700)
                let window = FloatingPanel(shadow: false)
                window.appearance = host.appearance
                window.setContentSize(size)
                window.contentView = host
                defer { window.contentView = nil }
                try capture(host, dark ? "panel-dark" : "panel-light")
            }
            model.waitForSelection()
            model.setSong(MusicTrack(source: .appleMusic, title: "Evening Trains", artist: "North Window",
                                     isPlaying: false, canControl: true))
            try render(model, now, "mixed-paused")
            model.setSong(MusicTrack(source: .appleMusic, title: "Evening Trains", artist: "North Window",
                                     isPlaying: true, canControl: false))
            try render(model, now, "mixed-readonly")
            try render(model, now, "alert", event: event)
            hub.toggleTitles()
            #expect(NotchPeek(model: model).agents.allSatisfy { $0.title == nil })
        }
    }

    private func render(_ model: HubModel, _ now: Date, _ name: String, event: NotchEvent? = nil) throws {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 950, width: (display.width - 185) / 2, height: 32)
        let right = left.offsetBy(dx: left.width + 185, dy: 0)
        let placement = try #require(NotchPlacement(display: display, safeTop: 32, left: left, right: right))
        #expect(placement.acceptsAgentMark(at: CGPoint(x: placement.frame.maxX + 8, y: placement.frame.midY)))
        #expect(!placement.acceptsAgentMark(at: CGPoint(x: placement.frame.maxX + 24, y: placement.frame.midY)))
        let content = NotchButton.Content()
        content.placement = placement
        content.summary = Summary(model)
        content.snapshot = NotchPeek(model: model)
        content.displayDate = now
        content.isOpen = event == nil
        let host = NotchHostingView(rootView: NotchButton(content: content, onPress: {}, onWait: {}))
        let panel = FloatingPanel(shadow: false)
        panel.setFrame(placement.windowFrame, display: false)
        host.frame = CGRect(origin: .zero, size: placement.windowFrame.size)
        panel.contentView = host
        defer { panel.contentView = nil }
        host.synchronize(event: event)
        let bounds = try #require(host.presentedPath?.boundingBoxOfPath)
        #expect(bounds.height <= 32 + NotchPeek.maximumHeight && bounds.width <= 470)
        if let event, event.kind == .agent {
            var target: String?
            model.agents.jump = { target = $0.id; return true }
            host.onOpenAgent = { item in
                if let id = item.agentID { model.agents.open(id, waitingOnly: true) }
            }
            let point = CGPoint(x: placement.frame.maxX + 10, y: placement.frame.minY - 24)
            #expect(host.overPill(point))
            let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: panel.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            host.mouseDown(with: click)
            #expect(target == event.agentID && target != nil)
        }
        try capture(host, name)
        if event?.kind == .agent {
            host.synchronize()
            host.showAttention(true)
            try capture(host, "mark")
        }
    }

    private func capture(_ host: NSView, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["ARRIVE_Q16_RENDERS"] else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = size
        host.cacheDisplay(in: host.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
