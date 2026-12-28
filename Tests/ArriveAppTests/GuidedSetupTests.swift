import AppKit
import ArriveIPC
import Testing
@testable import Arrive

/// Setup from the first tick to the first event. Made-up apps, a made-up home
/// folder and made-up answers. No real agent is asked or opened.
@MainActor
struct GuidedSetupTests {
    @MainActor private final class Home {
        let folder = URL(fileURLWithPath: "/private/tmp/ArG-" + UUID().uuidString.prefix(8))
        let suite = "GuidedSetup-" + UUID().uuidString
        let defaults: UserDefaults
        var running: [AgentProvider: Date] = [:], installed: Set<AgentProvider> = [], links: [String] = []
        /// What Codex would say, and when it last wrote its settings.
        nonisolated(unsafe) var answer: Bool? = false, stamp = "1", asked = 0

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        }

        func model() throws -> HubModel {
            let command = folder.appendingPathComponent("arrivectl")
            if !FileManager.default.fileExists(atPath: command.path) { try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: command.path) }
            let model = HubModel(defaults: defaults, agentConnection: AgentConnection(home: folder, executable: command))
            let paths = try HubPaths(directory: folder.appendingPathComponent("run"))
            model.paths = paths
            model.agents.apps = AgentApps(running: { [unowned self] provider in
                running[provider].map { [.init(place: URL(fileURLWithPath: "/made-up.app"), launched: $0, quit: {}, hasQuit: { false })] } ?? []
            }, place: { [unowned self] in installed.contains($0) ? URL(fileURLWithPath: "/made-up/\($0.rawValue).app") : nil },
            open: { _ in }, openLink: { [unowned self] link, app in links.append(link.absoluteString + " in " + app.lastPathComponent) })
            model.agents.codex = CodexTrust(stamp: { [unowned self] in stamp }, ask: { [unowned self] in asked += 1; return answer })
            model.agents.start(paths)
            return model
        }

        func connect(_ model: HubModel, _ agents: [AgentProvider]) async throws {
            model.agents.connect(agents)
            try await until { !model.agents.busy && !model.agents.askingCodex }
            try #require(model.agents.enabled.isSuperset(of: agents))
        }
        func until(_ done: () -> Bool) async throws {
            for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            try #require(done())
        }
        func close(_ models: HubModel...) {
            models.forEach { $0.stop() }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func event(_ hub: AgentHub, _ provider: AgentProvider) throws {
        hub.receive(try AgentPacket(provider: provider, session: "guided", event: "SessionStart"))
    }

    /// Nobody has to come back and tick it.
    @Test func codexMovesOnWhenItSaysTheHooksAreTrusted() async throws {
        let home = try Home(), model = try home.model(), hub = model.agents
        defer { home.close(model) }
        home.installed = [.codex]
        #expect(hub.setup(.codex) == .off && home.asked == 0)
        try await home.connect(model, [.codex])
        #expect(hub.setup(.codex) == .stepLeft && home.asked == 1)
        let step = hub.step(.codex)
        #expect(step.how.contains { $0.contains("Trust all") } && step.how.contains { $0.contains("“Hook 1”") })
        hub.take(step, for: .codex)
        try await home.until { !home.links.isEmpty }
        #expect(home.links == ["codex://settings in codex.app"])
        // Codex is asked again only after it wrote something.
        for _ in 0..<5 { hub.checkCodex() }
        #expect(home.asked == 1)
        home.stamp = "2"
        hub.checkCodex()
        try await home.until { !hub.askingCodex }
        #expect(home.asked == 2 && hub.setup(.codex) == .stepLeft)
        home.stamp = "3"; home.answer = true
        hub.checkCodex()
        try await home.until { hub.setup(.codex) == .waiting }
        #expect(hub.unfinished == nil && hub.status(.codex) == "Waiting for its first task.")
        // Trusted isn't working. That needs an event.
        try event(hub, .codex)
        #expect(hub.setup(.codex) == .working)
        home.stamp = "4"
        hub.checkCodex()
        #expect(!hub.askingCodex && home.asked == 3)
    }

    @Test func withoutAnAnswerFromCodexTheStepStaysUntilAnEvent() async throws {
        let home = try Home(), model = try home.model(), hub = model.agents
        defer { home.close(model) }
        home.answer = nil
        try await home.connect(model, [.codex])
        // Only the command is on this Mac. There is no window to open.
        #expect(hub.setup(.codex) == .stepLeft && hub.step(.codex).action == nil)
        #expect(hub.step(.codex).how.first == "Start codex in Terminal." && hub.unfinished == .codex)
        try event(hub, .codex)
        #expect(hub.setup(.codex) == .working && hub.unfinished == nil)
    }

    @Test(arguments: [AgentProvider.zcode, .opencode, .antigravity, .cursor])
    func anAppThatWasOpenNeedsReopeningAlsoAfterArriveRestarts(_ provider: AgentProvider) async throws {
        let home = try Home(), model = try home.model()
        defer { home.close(model) }
        home.installed = [provider]
        home.running[provider] = .now - 600
        try await home.connect(model, [provider])
        #expect(model.agents.setup(provider) == .stepLeft && model.agents.unfinished == provider)
        let next = try home.model()
        defer { next.stop() }
        #expect(next.agents.unfinished == provider)
        // Reopened by the person. No event yet, and nothing left to do.
        home.running[provider] = .now + 1
        #expect(next.agents.setup(provider) == .waiting && next.agents.unfinished == nil)
        home.running[provider] = nil
        #expect(next.agents.setup(provider) == .waiting)
    }

    /// All 13. A tool that only needs a new session is never a step.
    @Test func everyAgentHasAWayToItsFirstEvent() async throws {
        let home = try Home(), model = try home.model(), hub = model.agents
        defer { home.close(model) }
        #expect(AgentProvider.allCases.count == 13)
        try await home.connect(model, AgentProvider.allCases)
        #expect(hub.failures.isEmpty)
        for provider in AgentProvider.allCases {
            #expect(hub.setup(provider) == (provider == .codex ? .stepLeft : .waiting), "\(provider)")
            #expect(!hub.step(provider).line.isEmpty)
            try event(hub, provider)
            #expect(hub.setup(provider) == .working, "\(provider)")
        }
        #expect(hub.unfinished == nil)
    }

    /// The window can be closed. The open notch keeps one line until it's done
    /// or put away.
    @Test func theNotchKeepsOneLineUntilItIsClosed() async throws {
        let home = try Home(), model = try home.model(), hub = model.agents
        defer { home.close(model) }
        home.running[.cursor] = .now - 600
        hub.finder = { [.codex, .cursor, .qwen] }
        // Setup answers the music question first. Only one line at a time.
        model.declinePlayback()
        try await home.connect(model, [.codex, .cursor])
        hub.findAgents()
        #expect(NotchPeek(model: model).connect == "Codex: one step left" && NotchPeek(model: model).stepLeft == .codex)
        hub.leaveStep(.codex)
        #expect(NotchPeek(model: model).connect == "Cursor: one step left")
        hub.leaveStep(.cursor)
        // Then the next question: a tool that was installed later.
        #expect(NotchPeek(model: model).connect == "Qwen Code isn’t connected" && NotchPeek(model: model).stepLeft == nil)
        hub.declineUnconnected()
        #expect(NotchPeek(model: model).connect == nil)
        let next = try home.model()
        defer { next.stop() }
        next.agents.checkCodex()
        try await home.until { next.agents.codexAsked }
        #expect(next.agents.unfinished == nil && next.agents.setup(.codex) == .stepLeft)
    }

    /// After a start Arrive doesn't claim anything before Codex has answered.
    @Test func noLineBeforeCodexHasAnswered() async throws {
        let home = try Home(), model = try home.model()
        defer { home.close(model) }
        try await home.connect(model, [.codex])
        let next = try home.model()
        defer { next.stop() }
        #expect(next.agents.unfinished == nil)
        home.answer = true
        next.agents.checkCodex()
        try await home.until { next.agents.codexAsked }
        #expect(next.agents.unfinished == nil && next.agents.setup(.codex) == .waiting)
    }

    @Test func onlyArrivesOwnHooksDecide() throws {
        func trusted(_ hooks: String) throws -> Bool? {
            try JSONDecoder().decode(CodexTrust.Hooks.self, from: Data(#"{"data":[{"cwd":"/","hooks":[\#(hooks)]}]}"#.utf8)).trusted
        }
        func hook(_ status: String, _ command: String = #"\"/a/arrivectl\" agent-hook codex"#, on: Bool = true) -> String {
            #"{"command":"\#(command)","enabled":\#(on),"trustStatus":"\#(status)","key":"k"}"#
        }
        #expect(try trusted("") == nil && trusted(hook("trusted", "other")) == nil)
        #expect(try trusted(hook("trusted")) == true && trusted(hook("trusted") + "," + hook("untrusted", "other")) == true)
        #expect(try trusted(hook("trusted") + "," + hook("untrusted")) == false && trusted(hook("modified")) == false)
        #expect(try trusted(hook("trusted", on: false)) == false && trusted(#"{"command":null}"#) == nil)
    }

    /// The same short session as for the limits, with a made-up program.
    @Test func codexIsAskedOverItsOwnConnection() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/ArT-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = folder.appendingPathComponent("codex")
        func write(_ last: String) throws {
            try Data("""
            #!/bin/bash
            read -r a; echo '{"id":1,"result":{}}'; read -r b; read -r c
            echo "$c" > "$HOME/question"
            echo '\(last)'
            """.utf8).write(to: program)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }
        try write(#"{"id":2,"result":{"data":[{"cwd":"/","hooks":[{"command":"arrivectl agent-hook codex","enabled":true,"trustStatus":"trusted"}]}]}}"#)
        #expect(await CodexTrust.read(executable: program, home: folder.path, timeout: 3) == true)
        #expect(try String(contentsOf: folder.appendingPathComponent("question"), encoding: .utf8).contains(#""method":"hooks/list""#))
        try write(#"{"id":2,"error":{"code":-32601,"message":"made up"}}"#)
        #expect(await CodexTrust.read(executable: program, home: folder.path, timeout: 3) == nil)
    }
}
