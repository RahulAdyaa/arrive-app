import ArriveIPC
import Foundation
import Testing
@testable import Arrive

/// Settings files of the newer agents, in a made-up home folder.
final class NewAgentsConnectionTests {
    let home = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
    let fm = FileManager.default
    var service: AgentConnection { AgentConnection(home: home, executable: URL(fileURLWithPath: "/usr/bin/true")) }

    init() throws {
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
    }

    deinit { try? fm.removeItem(at: home) }

    func file(_ provider: AgentProvider) -> URL {
        let place = provider.info.settings
        return place.folders.reduce(home) { $0.appendingPathComponent($1) }.appendingPathComponent(place.file)
    }

    func write(_ text: String, to file: URL) throws {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func text(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }

    func object(_ file: URL) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)
    }

    func json(_ text: String) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
    }

    /// Runs a hook the way the agent does, with Arrive gone.
    func run(_ command: String) throws -> (output: String, status: Int32) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path]
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return (String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), process.terminationStatus)
    }

    /// Both keep their settings below ~/.gemini, in files of their own.
    @Test func antigravityAndGeminiDontTouchEachOther() throws {
        let a = file(.antigravity), g = file(.gemini)
        #expect(a.path.hasSuffix("/.gemini/config/hooks.json") && g.path.hasSuffix("/.gemini/settings.json"))
        let mineA = #"{"mine":{"Stop":[{"type":"command","command":"a"}]}}"#
        let mineG = #"{"theme":"dark","hooks":{"AfterAgent":[{"hooks":[{"type":"command","command":"g"}]}]}}"#
        try write(mineA, to: a)
        try write(mineG, to: g)
        try service.connect(.antigravity)
        #expect(try text(g) == mineG)
        let withA = try text(a)
        try service.connect(.gemini)
        #expect(try text(a) == withA && !text(g).contains("agent-hook antigravity") && !withA.contains("agent-hook gemini"))
        let withG = try text(g)
        try service.disconnect(.antigravity)
        #expect(try object(a) == json(mineA) && text(g) == withG)
        try service.disconnect(.gemini)
        #expect(try object(g) == json(mineG) && object(a) == json(mineA))
    }

    /// Many developers keep their settings in one folder and link to them.
    @Test(arguments: [true, false]) func linkedSettingsAreLeftAloneWithAReason(_ wholeFolder: Bool) throws {
        let real = home.appendingPathComponent("dotfiles/.claude/settings.json"), mine = file(.claude)
        try write("{}", to: real)
        if wholeFolder {
            try fm.createSymbolicLink(at: mine.deletingLastPathComponent(), withDestinationURL: real.deletingLastPathComponent())
        } else {
            try fm.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: mine, withDestinationURL: real)
        }
        let error = #expect(throws: (any Error).self) { try service.connect(.claude) }
        #expect(error?.localizedDescription == "Claude’s settings are a link to another place. Arrive doesn’t follow links, so it changed nothing.")
        #expect(try text(real) == "{}")
    }

    @Test func antigravityGetsOneNamedEntryBesideOthers() throws {
        let mine = file(.antigravity)
        #expect(mine.path.hasSuffix(".gemini/config/hooks.json"))
        try service.disconnect(.antigravity)
        #expect(!fm.fileExists(atPath: mine.path))
        let original = #"{"my-linter-hook":{"PostToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"mine","timeout":10}]}]}}"#
        try write(original, to: mine)
        try service.connect(.antigravity)
        let ours = try #require(object(mine)["arrive"] as? [String: [[String: Any]]])
        #expect(Set(ours.keys) == ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"])
        // Tools have groups with a matcher. The rest are plain lists.
        for event in ["PreToolUse", "PostToolUse"] {
            let group = try #require(ours[event]?.first)
            #expect(group["matcher"] as? String == "*" && (group["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int == 1)
        }
        for event in ["SessionStart", "PreInvocation", "Stop"] {
            #expect(ours[event]?.first?["timeout"] as? Int == 1 && ours[event]?.first?["hooks"] == nil)
        }
        let first = try text(mine)
        try service.connect(.antigravity)
        #expect(try text(mine) == first)
        try service.disconnect(.antigravity)
        #expect(try object(mine) == json(original))
    }

    /// `{}` is its documented way to change nothing.
    @Test func antigravitysHookAnswersThatNothingChanges() throws {
        try service.connect(.antigravity)
        let stop = try #require(((object(file(.antigravity))["arrive"] as? [String: Any])?["Stop"] as? [[String: Any]])?.first)
        let command = try #require(stop["command"] as? String)
        try fm.removeItem(at: home.appendingPathComponent("Library/Application Support/Arrive"))
        let result = try run(command)
        #expect(result.output == "{}\n" && result.status == 0)
    }

    @Test func antigravitysOwnSwitchIsTurnedOnOnlyForArrive() throws {
        try service.connect(.antigravity)
        let on = try object(file(.antigravity))
        try write(text(file(.antigravity)).replacingOccurrences(of: #""arrive": {"#, with: #""arrive": { "enabled": false,"#), to: file(.antigravity))
        try service.connect(.antigravity)
        #expect(try object(file(.antigravity)) == on)
        let shared = #"{"arrive":{"enabled":false,"Stop":[{"command":"mine"}]}}"#
        try write(shared, to: file(.antigravity))
        #expect(throws: (any Error).self) { try service.connect(.antigravity) }
        #expect(try text(file(.antigravity)) == shared)
    }
}

extension NewAgentsConnectionTests {
    private func hook(_ provider: AgentProvider) -> String {
        #""$HOME/Library/Application Support/Arrive/arrivectl" agent-hook "# + provider.rawValue + " >/dev/null 2>&1 || :"
    }

    private func names(beside file: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted()
    }

    @Test(arguments: [(AgentProvider.qwen, ".qwen/settings.json", 1), (.qoder, ".qoder/settings.json", 1), (.gemini, ".gemini/settings.json", 1000)])
    func agentsLikeClaudeKeepTheirOtherSettings(_ provider: AgentProvider, _ path: String, _ second: Int) throws {
        #expect(file(provider).path.hasSuffix(path))
        let original = #"{"model":"m","hooks":{"Notification":[{"matcher":"x","hooks":[{"type":"command","command":"mine"}]}]}}"#
        try write(original, to: file(provider))
        try service.connect(provider)
        let hooks = try #require(object(file(provider))["hooks"] as? [String: [[String: Any]]])
        #expect(Set(hooks.keys) == Set(provider.info.hooks.map(\.name)))
        for (event, groups) in hooks {
            let handler = try #require((groups.last?["hooks"] as? [[String: Any]])?.first)
            #expect(handler["command"] as? String == hook(provider) && handler["type"] as? String == "command", "\(event)")
            // They wait for it, so that events can't overtake each other.
            #expect(handler["timeout"] as? Int == second && handler["async"] == nil)
        }
        try service.disconnect(provider)
        #expect(try object(file(provider)) == json(original))
    }

    /// Printing anything could reach the model, and a failure could block it.
    @Test(arguments: [AgentProvider.qwen, .qoder, .droid, .gemini, .copilot, .kiro, .kimi, .cursor])
    func theHookIsSilentAndSucceedsWithoutArrive(_ provider: AgentProvider) throws {
        let result = try run(hook(provider))
        #expect(result.output.isEmpty && result.status == 0)
        try service.connect(provider)
        #expect(try text(file(provider)).contains("agent-hook " + provider.rawValue))
    }

    @Test func qwensOwnSwitchStaysOff() throws {
        let off = #"{"disableAllHooks":true}"#
        try write(off, to: file(.qwen))
        #expect(throws: (any Error).self) { try service.connect(.qwen) }
        #expect(try text(file(.qwen)) == off)
    }

    @Test func droidsEventsStandAtTheTop() throws {
        #expect(file(.droid).path.hasSuffix(".factory/hooks.json"))
        let original = #"{"PreToolUse":[{"matcher":"Execute","hooks":[{"type":"command","command":"mine"}]}]}"#
        try write(original, to: file(.droid))
        try service.connect(.droid)
        let all = try object(file(.droid))
        #expect(all["hooks"] == nil && Set(all.allKeys as? [String] ?? []) == Set(AgentProvider.droid.info.hooks.map(\.name)))
        #expect((all["PreToolUse"] as? [Any])?.count == 2)
        try service.disconnect(.droid)
        #expect(try object(file(.droid)) == json(original))
    }

    /// An event in hooks.json replaces the same one in settings.json, and the
    /// file itself replaces an older one. Neither may happen to somebody's hooks.
    @Test(arguments: [("settings.json", #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]}]}}"#),
                      ("settings.json", "{ // mine\n \"hooks\": {} }"),
                      ("hooks/hooks.json", "{}"), ("hooks.json", #"{"hooksDisabled":true}"#)])
    func droidsOtherHooksAreNeverReplaced(_ name: String, _ content: String) throws {
        let other = home.appendingPathComponent(".factory/" + name)
        try write(content, to: other)
        #expect(throws: (any Error).self) { try service.connect(.droid) }
        #expect(try text(other) == content)
        #expect(name == "hooks.json" || !fm.fileExists(atPath: file(.droid).path))
    }

    @Test func droidsUnrelatedSettingsDontMatter() throws {
        try write(#"{"model":"m","hooks":{"PreCompact":[]}}"#, to: home.appendingPathComponent(".factory/settings.json"))
        try service.connect(.droid)
        #expect(fm.fileExists(atPath: file(.droid).path))
    }

    @Test func copilotAndKiroGetAFileOfTheirOwn() throws {
        try service.connect(.copilot)
        try service.connect(.kiro)
        #expect(file(.copilot).path.hasSuffix(".copilot/hooks/arrive.json") && file(.kiro).path.hasSuffix(".kiro/hooks/arrive.json"))
        let copilot = try object(file(.copilot))
        #expect(copilot["version"] as? Int == 1)
        let events = try #require(copilot["hooks"] as? [String: [[String: Any]]])
        #expect(Set(events.keys) == Set(AgentProvider.copilot.info.hooks.map(\.name)))
        for handlers in events.values {
            #expect(handlers.count == 1 && handlers[0]["command"] as? String == hook(.copilot) && handlers[0]["timeoutSec"] as? Int == 1)
        }
        let kiro = try object(file(.kiro))
        #expect(kiro["version"] as? String == "v1")
        let hooks = try #require(kiro["hooks"] as? [[String: Any]])
        #expect(Set(hooks.compactMap { $0["trigger"] as? String }) == Set(AgentProvider.kiro.info.hooks.map(\.name)))
        #expect(Set(hooks.compactMap { $0["name"] as? String }).count == hooks.count)
        for row in hooks {
            #expect((row["action"] as? [String: String]) == ["type": "command", "command": hook(.kiro)] && row["timeout"] as? Int == 1)
        }
    }

    @Test(arguments: [AgentProvider.copilot, .kiro])
    func aFileOfArrivesOwnIsRemovedAndSomebodyElsesIsnt(_ provider: AgentProvider) throws {
        try service.connect(provider)
        let first = try text(file(provider))
        try service.connect(provider)
        #expect(try text(file(provider)) == first && names(beside: file(provider)) == ["arrive.json"])
        try service.disconnect(provider)
        #expect(try names(beside: file(provider)).isEmpty)
        // Changed by hand, but still nothing except our hooks.
        try write(first.replacingOccurrences(of: ": 1", with: ": 2").replacingOccurrences(of: ":1", with: ":2"), to: file(provider))
        try service.disconnect(provider)
        #expect(try names(beside: file(provider)).count == 1 && !fm.fileExists(atPath: file(provider).path))
        for foreign in [#"{"hooks":{"Stop":[{"command":"mine"}]}}"#, "{}", "not JSON"] {
            try write(foreign, to: file(provider))
            #expect(throws: (any Error).self) { try service.connect(provider) }
            #expect(throws: (any Error).self) { try service.disconnect(provider) }
            #expect(try text(file(provider)) == foreign)
        }
    }

    @Test func cursorsHooksStandBesideOthers() throws {
        #expect(file(.cursor).path.hasSuffix(".cursor/hooks.json"))
        let original = #"{"version":1,"hooks":{"stop":[{"command":"mine"}],"preToolUse":[{"command":"mine","matcher":"Shell"}]}}"#
        try write(original, to: file(.cursor))
        try service.connect(.cursor)
        let hooks = try #require(object(file(.cursor))["hooks"] as? [String: [[String: Any]]])
        #expect(hooks["stop"]?.count == 2 && hooks["preToolUse"]?.count == 1)
        for hook in AgentProvider.cursor.info.hooks {
            #expect(hooks[hook.name]?.last as? NSDictionary == ["command": self.hook(.cursor), "timeout": 1])
        }
        try service.connect(.cursor)
        #expect((try object(file(.cursor))["hooks"] as? [String: [Any]])?["stop"]?.count == 2)
        try service.disconnect(.cursor)
        #expect(try object(file(.cursor)) == json(original))
    }

    /// Cursor needs the version, also in a file that Arrive starts.
    @Test func cursorsNewFileHasItsVersion() throws {
        try service.connect(.cursor)
        #expect(try object(file(.cursor))["version"] as? Int == 1)
    }

    @Test func kimisHooksGoToTheEndAndComeOutAgain() throws {
        #expect(file(.kimi).path.hasSuffix(".kimi-code/config.toml"))
        let original = "# mine\ndefault_model = \"k\"\n\n[[hooks]]\nevent = \"Stop\"\ncommand = \"mine\"\n\n[ui] # last\ntheme = \"dark\"\n"
        try write(original, to: file(.kimi))
        try service.connect(.kimi)
        let connected = try text(file(.kimi))
        #expect(connected.hasPrefix(original))
        #expect(connected.components(separatedBy: "[[hooks]]").count - 2 == AgentProvider.kimi.info.hooks.count)
        try service.connect(.kimi)
        #expect(try text(file(.kimi)) == connected)
        try service.disconnect(.kimi)
        #expect(try text(file(.kimi)) == original)
    }

    /// Checked with a real TOML reader. Any other field stops Kimi's whole file.
    @Test func kimisFileIsValidToml() throws {
        try write("default_model = \"k\"", to: file(.kimi))
        try service.connect(.kimi)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", "import sys,json\ntry: import tomllib\nexcept ImportError: sys.exit(7)\nprint(json.dumps(tomllib.load(open(sys.argv[1],'rb'))))", file(.kimi).path]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // Apple's own Python is too old to have one.
        if process.terminationStatus == 7 { return }
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["default_model"] as? String == "k")
        let hooks = try #require(root["hooks"] as? [[String: Any]])
        #expect(Set(hooks.compactMap { $0["event"] as? String }) == Set(AgentProvider.kimi.info.hooks.map(\.name)))
        for row in hooks {
            #expect(Set(row.keys) == ["event", "command", "timeout"] && row["command"] as? String == hook(.kimi) && row["timeout"] as? Int == 1)
        }
    }

    /// Kimi writes this file too, in its own style and order.
    @Test func kimisHooksAreFoundAfterItRewroteThem() throws {
        try service.connect(.kimi)
        let command = "\"\\\"$HOME/Library/Application Support/Arrive/arrivectl\\\" agent-hook kimi >/dev/null 2>&1 || :\""
        try write("[[hooks]]\ncommand = \(command)\nevent = \"Stop\"\ntimeout = 1\n\n# mine\n[ui]\ntheme = \"dark\"\n", to: file(.kimi))
        try service.disconnect(.kimi)
        #expect(try text(file(.kimi)) == "# mine\n[ui]\ntheme = \"dark\"\n")
    }

    @Test(arguments: ["hooks = []\n", "hooks = [{ event = \"Stop\", command = \"mine\" }]\n", "[hooks]\na = 1\n", "\"hooks\" = []\n",
                      "[hooks.x]\na = 1\n", "hooks.x = 1\n"])
    func kimisOtherWaysToWriteHooksAreLeftAlone(_ original: String) throws {
        try write(original, to: file(.kimi))
        #expect(throws: (any Error).self) { try service.connect(.kimi) }
        #expect(try text(file(.kimi)) == original)
    }
}

/// What the rows say, from the first event to the last.
@MainActor struct NewAgentsTrackerTests {
    private final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    private let clock = Clock()

    private func tracker() -> AgentTracker {
        let clock = clock
        return AgentTracker(automatic: false, now: { clock.now }, birth: { _ in 1 }, children: { _ in [] }, list: { _, reply in reply(nil) })
    }

    private func send(_ tracker: AgentTracker, _ provider: AgentProvider, _ event: String, after: TimeInterval = 2, title: String? = nil,
                      tool: String? = nil, request: String? = nil, reason: String? = nil, helper: String? = nil) {
        clock.now += after
        tracker.receive(AgentPacket(provider: provider, session: "s", event: event, at: clock.now, owner: 9, title: title, tool: tool,
                                    helper: helper, request: request, reason: reason))
        clock.now += 0.4
        tracker.tick()
    }

    @Test func antigravityRunsAsksAndFinishes() throws {
        let tracker = tracker()
        send(tracker, .antigravity, "UserPromptSubmit", title: "Fix the test")
        #expect(tracker.rows.first?.name == "Fix the test" && tracker.rows.first?.state == .working)
        send(tracker, .antigravity, "PreToolUse", tool: "Bash", request: "t1")
        // It may be waiting for an approval here, but nothing says so.
        #expect(tracker.rows.first?.state == .working && tracker.rows.first?.detail == "Running a command")
        send(tracker, .antigravity, "PostToolUse", tool: "Bash", request: "t1")
        send(tracker, .antigravity, "PreToolUse", tool: "AskUserQuestion", request: "t2")
        #expect(tracker.rows.first?.state == .waiting && tracker.rows.first?.detail == "Has a question")
        send(tracker, .antigravity, "PostToolUse", tool: "AskUserQuestion", request: "t2")
        #expect(tracker.rows.first?.state == .working)
        send(tracker, .antigravity, "Stop")
        #expect(tracker.rows.first?.state == .finished)
    }

    /// Its count of model calls may go on after an answer, and a background
    /// task can wake it. Either way the row must run again.
    @Test func workAfterTheEndStartsTheRowAgain() throws {
        let tracker = tracker()
        send(tracker, .antigravity, "UserPromptSubmit", title: "Fix the test")
        let start = try #require(tracker.rows.first?.since)
        send(tracker, .antigravity, "Working")
        #expect(tracker.rows.first?.since == start && tracker.rows.first?.state == .working)
        send(tracker, .antigravity, "Stop")
        send(tracker, .antigravity, "Working", title: "Now the docs")
        #expect(tracker.rows.count == 1 && tracker.rows.first?.state == .working)
        #expect(tracker.rows.first?.name == "Now the docs" && tracker.rows.first?.since != start)
    }

    /// A notification doesn't say which tool it is about.
    @Test(arguments: [AgentProvider.droid, .gemini, .copilot])
    func aNoticeEndsWithTheNextToolResult(_ provider: AgentProvider) {
        let tracker = tracker()
        send(tracker, provider, "UserPromptSubmit", title: "Fix the test")
        send(tracker, provider, "Notification", reason: "permission_prompt")
        #expect(tracker.rows.first?.state == .waiting && tracker.rows.first?.detail == "Needs approval")
        send(tracker, provider, "PostToolUse", tool: "Bash")
        #expect(tracker.rows.first?.state == .working)
        send(tracker, provider, "Notification", reason: "elicitation_dialog")
        #expect(tracker.rows.first?.detail == "Has a question")
        send(tracker, provider, "Stop")
        #expect(tracker.rows.first?.state == .finished)
    }

    @Test(arguments: [AgentProvider.qwen, .qoder, .kiro, .kimi])
    func aRequestNamesItsToolAndEndsWithIt(_ provider: AgentProvider) {
        let tracker = tracker()
        send(tracker, provider, "UserPromptSubmit", title: "Fix the test")
        send(tracker, provider, "PreToolUse", tool: "Bash")
        send(tracker, provider, "PermissionRequest", tool: "Bash")
        #expect(tracker.rows.first?.detail == "Wants to run a command")
        send(tracker, provider, "PostToolUse", tool: "Bash")
        #expect(tracker.rows.first?.state == .working)
    }

    @Test func kimisAnswerHidesTheRequestAtOnce() {
        let tracker = tracker()
        send(tracker, .kimi, "UserPromptSubmit", title: "Fix the test")
        send(tracker, .kimi, "PermissionRequest", tool: "Bash")
        send(tracker, .kimi, "PermissionDenied", tool: "Bash")
        #expect(tracker.rows.first?.state == .working)
    }

    /// A helper of Droid's is a session of its own that never has a prompt.
    @Test func droidsHelpersGetNoRowOfTheirOwn() {
        let tracker = tracker()
        send(tracker, .droid, "PreToolUse", tool: "Bash")
        #expect(tracker.rows.isEmpty)
        send(tracker, .droid, "UserPromptSubmit", title: "Fix the test")
        #expect(tracker.rows.count == 1)
    }

    /// Nothing says when somebody stops one of these.
    @Test(arguments: [AgentProvider.gemini, .copilot, .kiro])
    func aQuietTurnDoesntRunForever(_ provider: AgentProvider) throws {
        let tracker = tracker()
        send(tracker, provider, "UserPromptSubmit", title: "Fix the test")
        clock.now += 290
        tracker.tick()
        #expect(tracker.rows.first?.state == .working && tracker.rows.first?.detail == "Working")
        // It may have been stopped or run something long. Say what is known.
        clock.now += 20
        tracker.tick()
        let quiet = try #require(tracker.rows.first)
        #expect(quiet.state == .quiet && quiet.detail == "No news for 5 min")
        #expect(quiet.elapsed == 0 && quiet.isActive)
        clock.now += 120
        tracker.tick()
        #expect(tracker.rows.first?.detail == "No news for 7 min" && tracker.rows.first?.elapsed == 0)
        // Anything it does shows that it still runs.
        send(tracker, provider, "PostToolUse", tool: "Bash")
        #expect(tracker.rows.first?.state == .working && tracker.rows.first?.elapsed == nil)
        clock.now += 3_590
        tracker.tick()
        #expect(tracker.rows.first?.state == .quiet)
        clock.now += 20
        tracker.tick()
        #expect(tracker.rows.first?.state == .stopped)
    }

    /// Closing the agent, or its terminal, ends the row within a second.
    @Test(arguments: AgentProvider.allCases)
    func closingTheAgentEndsItsRow(_ provider: AgentProvider) {
        let clock = clock
        var running = true
        let tracker = AgentTracker(automatic: false, now: { clock.now }, birth: { _ in running ? 1 : nil },
                                   children: { _ in [] }, list: { _, reply in reply(nil) })
        send(tracker, provider, "UserPromptSubmit", title: "Fix the test")
        #expect(tracker.rows.first?.state == .working)
        running = false
        clock.now += 1.1
        tracker.tick()
        #expect(tracker.rows.first?.state == .stopped)
    }

    @Test func aHelperKeepsItsMainConversationGoing() {
        let tracker = tracker()
        send(tracker, .antigravity, "UserPromptSubmit", title: "Fix the test")
        send(tracker, .antigravity, "SubagentStart", helper: "h1")
        #expect(tracker.rows.first?.detail == "Working · 1 helper")
        send(tracker, .antigravity, "Stop")
        #expect(tracker.rows.first?.state == .working)
        send(tracker, .antigravity, "SubagentStop", helper: "h1")
        #expect(tracker.rows.first?.state == .finished)
    }
}
