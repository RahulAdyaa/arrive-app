import AppKit
import ArriveIPC
import SwiftUI
import Testing
@testable import Arrive

/// Made-up apps. No test quits or opens a real one.
@MainActor private final class FakeApps {
    final class App {
        let place: URL
        var launched: Date?
        var refuses = false, hasQuit = false
        init(_ place: URL, _ launched: Date?) { self.place = place; self.launched = launched }
    }
    var open: [AgentProvider: [App]] = [:]
    var installed: Set<AgentProvider> = []
    var log: [String] = []

    static func place(_ provider: AgentProvider) -> URL { URL(fileURLWithPath: "/made-up/\(provider.rawValue).app") }

    /// It is open since before Arrive was connected.
    @discardableResult func start(_ provider: AgentProvider, _ launched: Date? = .distantPast) -> App {
        let app = App(Self.place(provider), launched)
        installed.insert(provider)
        open[provider, default: []].append(app)
        return app
    }

    var apps: AgentApps {
        AgentApps(running: { [unowned self] provider in
            (open[provider] ?? []).filter { !$0.hasQuit }.map { app in
                .init(place: app.place, launched: app.launched, quit: { [unowned self] in
                    log.append("quit " + app.place.lastPathComponent)
                    if !app.refuses { app.hasQuit = true }
                }, hasQuit: { app.hasQuit })
            }
        }, place: { [unowned self] in installed.contains($0) ? Self.place($0) : nil },
        open: { [unowned self] place in
            log.append("open " + place.lastPathComponent)
            start(AgentProvider(rawValue: place.deletingPathExtension().lastPathComponent)!, .now)
        }, openLink: { [unowned self] link, app in
            log.append("open \(link) in " + app.lastPathComponent)
        }, patience: .milliseconds(300))
    }
}

/// Setup with a made-up home folder. No real agent settings are touched.
@MainActor private final class SetupHome {
    let home = URL(fileURLWithPath: "/private/tmp/ArS-" + UUID().uuidString.prefix(8))
    let suite = "ArriveSetupWindow-" + UUID().uuidString
    let defaults: UserDefaults
    let input = PermissionInput()
    let music: MusicMonitor
    let model: HubModel
    let fake = FakeApps()

    init(music: MusicMonitor? = nil) throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let command = home.appendingPathComponent("Arrive.app/Contents/MacOS/arrivectl")
        try FileManager.default.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: command.path)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Application Support"),
                                                withIntermediateDirectories: true)
        self.music = music ?? MusicMonitor(running: { _ in nil }, send: { _, _, _ in nil })
        model = HubModel(defaults: defaults, musicMonitor: self.music, soundMonitor: SoundMonitor(input: input),
                         agentConnection: AgentConnection(home: home, executable: command), songGap: .zero)
        let paths = try HubPaths(directory: home.appendingPathComponent("run"))
        model.paths = paths
        model.agents.apps = fake.apps
        model.agents.start(paths)
        model.setSoundDisplay(available: true)
    }

    func folder(_ name: String) throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
    }

    func settle() async throws {
        for _ in 0..<400 where model.agents.busy { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!model.agents.busy)
    }

    func hear(_ provider: AgentProvider) throws {
        model.agents.receive(try AgentPacket(provider: provider, session: "setup", event: "SessionStart"))
    }

    func close() {
        model.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: home)
    }
}

@MainActor struct SetupTests {
    @Test func onlyAgentsOnThisMacAreFound() throws {
        let setup = try SetupHome()
        defer { setup.close() }
        func found(_ app: String? = nil) -> [AgentProvider] {
            AgentFinder.found(home: setup.home, programs: [setup.home.path + "/bin"], hasApp: { $0 == app })
        }
        #expect(found() == [])
        #expect(found("dev.zcode.app") == [.zcode])
        try setup.folder(".claude")
        try setup.folder(".config/opencode")
        #expect(found() == [.claude, .opencode])
        try setup.folder("bin")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: setup.home.path + "/bin/codex")
        #expect(found() == [.claude, .codex, .opencode])
    }

    /// Not everybody uses Homebrew.
    @Test(arguments: [".local/bin", ".volta/bin", ".cargo/bin", "Library/pnpm", ".local/share/mise/shims", ".asdf/shims",
                      ".nvm/versions/node/v24.1.0/bin", "Library/Application Support/fnm/node-versions/v24.1.0/installation/bin"])
    func programsAreFoundWhereverTheirInstallerPutsThem(_ folder: String) throws {
        let setup = try SetupHome()
        defer { setup.close() }
        try setup.folder(folder)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: setup.home.path + "/" + folder + "/gemini")
        #expect(AgentFinder.found(home: setup.home, programs: [], hasApp: { _ in false }) == [.gemini])
    }

    /// The line in the open notch. One agent needs no list of ticks.
    @Test func connectInTheNotchTakesOneAgentAndLeavesSeveralToTheWindow() async throws {
        let setup = try SetupHome()
        defer { setup.close() }
        try setup.folder(".claude")
        let hub = setup.model.agents, settings = setup.home.appendingPathComponent(".claude/settings.json")
        var windows = 0
        setup.model.onSetup = { windows += 1 }
        hub.finder = { [.claude, .zcode] }
        hub.findAgents()
        setup.model.connectFound()
        #expect(windows == 1 && !hub.busy && hub.enabled.isEmpty && !FileManager.default.fileExists(atPath: settings.path))
        hub.decline([.zcode])
        setup.model.connectFound()
        try await setup.settle()
        #expect(windows == 2 && hub.enabled == [.claude] && hub.unconnected.isEmpty)
        #expect(FileManager.default.fileExists(atPath: settings.path))
        // Disconnecting is an answer too.
        hub.configure(.claude)
        try await setup.settle()
        #expect(hub.enabled.isEmpty && hub.unconnected.isEmpty)
    }

    @Test func codexIsFoundWhereverItIsInstalled() {
        let paths = CodexLimits.paths(home: "/Users/a")
        #expect(paths.contains("/Applications/Codex.app/Contents/Resources/codex"))
        #expect(paths.contains("/Users/a/Applications/Codex.app/Contents/Resources/codex"))
        #expect(paths.contains("/Users/a/.volta/bin/codex") && paths.contains("/opt/homebrew/bin/codex"))
    }

    @Test func turnOnConnectsTheTickedAgentsAndWorkingWaitsForAnEvent() async throws {
        let setup = try SetupHome()
        defer { setup.close() }
        let model = setup.model
        try setup.folder(".claude")
        let settings = setup.home.appendingPathComponent(".claude/settings.json")
        let before = Data(#"{"theme":"dark"}"#.utf8)
        try before.write(to: settings)
        let choices = SetupChoices(found: [.claude, .codex, .zcode], first: true)
        choices.agents.remove(.zcode)
        choices.music = false
        choices.turnOn(model)
        choices.turnOn(model) // A second click while it works.
        try await setup.settle()
        #expect(model.agents.enabled == [.claude, .codex] && model.agents.failures.isEmpty)
        #expect(model.agents.answering.isEmpty)
        #expect(model.showBrowserDownloads && !model.showsPlayback && !model.offersPlayback)
        #expect(try Data(contentsOf: settings) != before)
        let copies = FileManager.default.enumerator(at: setup.home, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        #expect(copies.contains { $0 != settings && (try? Data(contentsOf: $0)) == before })
        #expect(!model.agents.hasReported(.claude) && !model.agents.hasReported(.codex))
        try setup.hear(.claude)
        #expect(model.agents.hasReported(.claude) && !model.agents.hasReported(.codex))
        // After a restart only the one that never reported still has a step left.
        let next = AgentHub(defaults: setup.defaults, connection: AgentConnection(home: setup.home))
        #expect(next.worked == [.claude] && !next.hasReported(.claude) && next.enabled == [.claude, .codex])
    }

    @Test func oneAgentThatFailsDoesNotStopTheOthers() async throws {
        let setup = try SetupHome()
        defer { setup.close() }
        try setup.folder(".claude")
        try Data("not json".utf8).write(to: setup.home.appendingPathComponent(".claude/settings.json"))
        let choices = SetupChoices(found: [.claude, .codex], first: true)
        choices.music = false
        choices.turnOn(setup.model)
        try await setup.settle()
        #expect(setup.model.agents.enabled == [.codex] && setup.model.agents.failures[.claude] != nil)
        #expect(choices.hasWork(setup.model))
    }

    @Test func aNewAgentLaterLeavesMusicAndDownloadsOn() async throws {
        let setup = try SetupHome()
        defer { setup.close() }
        let model = setup.model
        let first = SetupChoices(found: [.claude], first: true)
        first.turnOn(model)
        try await setup.settle()
        try #require(model.showsPlayback && model.showBrowserDownloads)
        let before = setup.defaults.dictionaryRepresentation().filter { !["agentProviders", "agentsConnectedAt"].contains($0.key) } as NSDictionary
        let later = SetupChoices(found: [.claude, .codex], first: false)
        #expect(!later.music && !later.downloads && later.hasWork(model))
        later.turnOn(model)
        try await setup.settle()
        #expect(model.agents.enabled == [.claude, .codex])
        #expect(model.showsPlayback && model.showBrowserDownloads && !later.hasWork(model))
        #expect(setup.defaults.dictionaryRepresentation().filter { !["agentProviders", "agentsConnectedAt"].contains($0.key) } as NSDictionary == before)
    }

    @Test func laterNothingIsTurnedOnUnasked() throws {
        let setup = try SetupHome()
        defer { setup.close() }
        #expect(setup.model.beginFirstLaunch() && !setup.model.beginFirstLaunch())
        let choices = SetupChoices(found: [], first: false)
        #expect(!choices.music && !choices.downloads && !choices.hasWork(setup.model))
    }

    @Test func systemAudioWaitsForThePlayersAnswer() async throws {
        guard #available(macOS 14.2, *) else { return }
        let answer = DispatchSemaphore(value: 0)
        let setup = try SetupHome(music: MusicMonitor(running: { $0 == .spotify ? getpid() : nil },
                                                      authorize: { _, _ in answer.wait() }, send: { _, _, _ in nil }))
        defer { setup.close() }
        setup.model.turnOnPlayback()
        #expect(setup.music.isAsking && setup.input.starts == 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(setup.input.starts == 0)
        answer.signal()
        for _ in 0..<200 where setup.input.starts == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!setup.music.isAsking && setup.input.starts == 1)
    }

    /// The window as it opens on a first start, and its real button.
    @Test func returnTurnsOnAndThenCloses() async throws {
        _ = NSApplication.shared
        let setup = try SetupHome()
        defer { setup.close() }
        let choices = SetupChoices(found: [.claude], first: true)
        choices.music = false
        var closed = false
        let host = NSHostingView(rootView: SetupView(model: setup.model, choices: choices, close: { closed = true }))
        let window = NSWindow(contentRect: CGRect(x: -15_000, y: -15_000, width: 400, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func pressReturn() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36))
            #expect(window.performKeyEquivalent(with: key))
        }
        try await pressReturn()
        try await setup.settle()
        #expect(setup.model.agents.enabled == [.claude] && setup.model.showBrowserDownloads && !closed)
        try await pressReturn()
        #expect(closed)
    }

    @Test func disconnectingFromTheScriptRestoresEverySetting() throws {
        let setup = try SetupHome()
        defer { setup.close() }
        try setup.folder(".claude")
        let settings = setup.home.appendingPathComponent(".claude/settings.json")
        try Data(#"{"theme":"dark"}"#.utf8).write(to: settings)
        let connection = AgentConnection(home: setup.home, executable: setup.home.appendingPathComponent("Arrive.app/Contents/MacOS/arrivectl"))
        for provider in [AgentProvider.claude, .opencode] { try connection.connect(provider) }
        #expect(Uninstall.disconnect(connection) == 0)
        let left = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: String])
        #expect(left == ["theme": "dark"])
        #expect(!FileManager.default.fileExists(atPath: setup.home.path + "/.config/opencode/plugins/arrive.js"))
        #expect(Uninstall.run(["Arrive"]) == nil)
    }

    /// Connected, with nothing heard from any of them yet.
    private func connected(_ agents: [AgentProvider]) async throws -> SetupHome {
        let setup = try SetupHome()
        let choices = SetupChoices(found: agents, first: true)
        choices.music = false
        choices.turnOn(setup.model)
        try await setup.settle()
        try #require(setup.model.agents.enabled == Set(agents))
        return setup
    }

    private func finish(_ hub: AgentHub) async throws {
        for _ in 0..<200 where !hub.reopening.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(hub.reopening.isEmpty)
    }

    @Test(arguments: [AgentProvider.antigravity, .zcode, .opencode, .cursor])
    func reopenRestartsTheAppOnceAndThenGoesAway(_ provider: AgentProvider) async throws {
        let setup = try await connected([provider])
        defer { setup.close() }
        let hub = setup.model.agents, name = provider.rawValue
        setup.fake.start(provider)
        let step = hub.step(provider)
        #expect(step.action == .reopen && step.title == "Reopen")
        hub.take(step, for: provider)
        hub.take(step, for: provider) // A second click while it works.
        #expect(hub.step(provider).action == nil)
        try await finish(hub)
        #expect(setup.fake.log == ["quit \(name).app", "open \(name).app"])
        #expect(hub.step(provider) == AgentStep(line: "Start a task there."))
        hub.take(step, for: provider) // A click on a button drawn earlier.
        #expect(hub.reopening.isEmpty && setup.fake.log.count == 2)
    }

    @Test func anAppThatDoesntQuitIsLeftAlone() async throws {
        let setup = try await connected([.cursor])
        defer { setup.close() }
        let hub = setup.model.agents, app = setup.fake.start(.cursor)
        app.refuses = true
        hub.take(hub.step(.cursor), for: .cursor)
        try await finish(hub)
        #expect(setup.fake.log == ["quit cursor.app"])
        #expect(hub.step(.cursor).line == "Finish there, then reopen it." && hub.step(.cursor).action == nil && hub.step(.cursor).isNeeded)
        // Later the person quits it themselves.
        app.hasQuit = true
        #expect(hub.step(.cursor).action == .open)
    }

    @Test func aRunningTaskIsNeverInterrupted() async throws {
        let setup = try await connected([.antigravity])
        defer { setup.close() }
        let hub = setup.model.agents
        setup.fake.start(.antigravity)
        let step = hub.step(.antigravity)
        hub.receive(try AgentPacket(provider: .antigravity, session: "one", event: "UserPromptSubmit"))
        #expect(hub.hasTask(.antigravity))
        #expect(hub.step(.antigravity).line == "Finish there, then reopen it." && hub.step(.antigravity).action == nil && hub.step(.antigravity).isNeeded)
        hub.take(step, for: .antigravity)
        #expect(hub.reopening.isEmpty && setup.fake.log.isEmpty)
    }

    @Test func aClosedAppIsOpenedAndACommandGetsOnlyWords() async throws {
        let setup = try await connected([.zcode, .opencode, .qwen, .claude])
        defer { setup.close() }
        let hub = setup.model.agents
        setup.fake.installed = [.zcode, .claude]
        #expect(hub.step(.zcode).action == .open && hub.step(.zcode).title == "Open")
        #expect(hub.step(.opencode) == AgentStep(line: "Start a new OpenCode session."))
        #expect(hub.step(.qwen).action == nil && hub.step(.claude).action == nil)
        hub.take(hub.step(.zcode), for: .zcode)
        for _ in 0..<100 where setup.fake.log.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(setup.fake.log == ["open zcode.app"] && hub.step(.zcode).action == nil)
    }

    @Test func codexOpensUntilItsFirstEvent() async throws {
        let setup = try await connected([.codex])
        defer { setup.close() }
        let hub = setup.model.agents
        #expect(hub.step(.codex).action == nil) // Only the command is here.
        setup.fake.start(.codex)
        let step = hub.step(.codex)
        #expect(step.title == "Open Codex Settings" && step.how.contains("Choose Hooks, then User config."))
        hub.take(step, for: .codex)
        for _ in 0..<100 where setup.fake.log.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(setup.fake.log == ["open codex://settings in codex.app"])
        // From here the row says Working, without a button.
        try setup.hear(.codex)
        #expect(hub.hasReported(.codex) && hub.worked.contains(.codex))
    }

    @Test func pictures() async throws {
        _ = NSApplication.shared
        let out = ProcessInfo.processInfo.environment["ARRIVE_SETUP_PICTURES"]
        for agents in [[AgentProvider](), [.claude, .codex], [.claude, .codex, .zcode, .opencode],
                       [.claude, .codex, .antigravity, .zcode, .cursor]] {
            let setup = try SetupHome()
            defer { setup.close() }
            let firstChoices = SetupChoices(found: agents, first: true)
            for agent in agents where agent == .zcode { setup.fake.installed.insert(agent) }
            for agent in agents where agent != .zcode && agent != .claude { setup.fake.start(agent) }
            func draw(_ step: String, model: HubModel? = nil, choices: SetupChoices? = nil) throws {
                let model = model ?? setup.model, choices = choices ?? firstChoices
                for dark in [false, true] {
                    let host = NSHostingView(rootView: SetupView(model: model, choices: choices, close: {}))
                    let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                                          backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = host
                    let size = host.fittingSize
                    #expect(size.width == 400 && size.height < 680)
                    window.setContentSize(size)
                    host.layoutSubtreeIfNeeded()
                    guard let out else { continue }
                    let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                        pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    image.size = size
                    host.cacheDisplay(in: host.bounds, to: image)
                    try #require(image.representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: "\(out)/\(agents.count)-\(step)-\(dark ? "dark" : "light").png"))
                }
            }
            try draw("1-before")
            firstChoices.turnOn(setup.model)
            try await setup.settle()
            #expect(setup.model.agents.enabled == Set(agents) && !firstChoices.hasWork(setup.model))
            try draw("2-after")
            if let first = agents.first {
                try setup.hear(first)
                try draw("3-working")
            }
            // Every step is done: Codex trusts the hooks, the others were reopened.
            if agents.contains(.codex) {
                setup.model.agents.codexTrusted = true
                for (agent, apps) in setup.fake.open { for app in apps where agent != .codex { app.launched = .now + 1 } }
                try draw("3-ready")
            }
            // Arrive was opened again, and there is one more agent on the Mac.
            guard agents == [.claude, .codex] else { continue }
            setup.model.stop()
            let next = HubModel(defaults: setup.defaults, agentConnection: AgentConnection(home: setup.home))
            defer { next.stop() }
            next.paths = try HubPaths(directory: setup.home.appendingPathComponent("run"))
            try draw("4-later", model: next, choices: SetupChoices(found: agents + [.opencode], first: false))
        }
    }
}
