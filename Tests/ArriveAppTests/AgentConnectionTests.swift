import ArriveIPC
import Foundation
import Testing
@testable import Arrive

final class AgentConnectionTests {
    private let home = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
    private let fm = FileManager.default
    private let cli = URL(fileURLWithPath: "/usr/bin/true")
    private var service: AgentConnection { AgentConnection(home: home, executable: cli) }
    private var link: URL { home.appendingPathComponent("Library/Application Support/Arrive/arrivectl") }

    init() throws {
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: home.appendingPathComponent("Library/Application Support"),
                               withIntermediateDirectories: true)
    }

    deinit { try? fm.removeItem(at: home) }

    private func settings(_ provider: AgentProvider) -> URL {
        home.appendingPathComponent(provider == .codex ? ".codex/hooks.json" : ".claude/settings.json")
    }

    private func backups(_ file: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bak" }
    }

    @Test func testNoSetupUntilClickAndRegistrationMatchesWire() throws {
        let connection = service
        #expect(!fm.fileExists(atPath: link.path))
        for provider in [AgentProvider.codex, .claude] {
            let file = settings(provider)
            try connection.disconnect(provider)
            #expect(!fm.fileExists(atPath: file.deletingLastPathComponent().path))
            try connection.connect(provider)
            try #expect(fm.destinationOfSymbolicLink(atPath: link.path) == cli.path)
            let first = try Data(contentsOf: file)
            let config = try #require(JSONSerialization.jsonObject(with: first) as? [String: Any])
            let hooks = try #require(config["hooks"] as? [String: [[String: [[String: Any]]]]])
            #expect(Set(hooks.keys) == AgentPacket.events(for: provider))
            for (name, groups) in hooks {
                #expect(groups.count == 1)
                let handler = try #require(groups.first?["hooks"]?.first)
                #expect(handler["type"] as? String == "command")
                #expect(handler["timeout"] as? Int == 1)
                #expect(handler["async"] as? Bool == (["SessionEnd", "Interrupt"].contains(name) ? nil : true))
                let command = try #require(handler["command"] as? String)
                #expect(command.contains(#""$HOME/Library/Application Support/Arrive/arrivectl" agent-hook "# + provider.rawValue))
                #expect(!command.contains(home.path))
            }
            try connection.connect(provider)
            try #expect(Data(contentsOf: file) == first)
            try #expect(backups(file).count == 0)
        }
        try connectionForBothDisconnects()
    }

    @Test func answeringAddsOneWaitingHookAndRemovesOnlyThat() throws {
        let connection = service
        let file = settings(.claude)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
        let theirs = #"{"model":"opus","hooks":{"PermissionRequest":[{"matcher":"Bash","hooks":[{"type":"command","command":"theirs"}]}]}}"#
        try Data(theirs.utf8).write(to: file)
        func handlers() throws -> [[String: Any]] {
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            let hooks = root?["hooks"] as? [String: [[String: Any]]]
            return (hooks?["PermissionRequest"] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        }
        try connection.connect(.claude)
        let connected = try Data(contentsOf: file)
        #expect(try handlers().count == 2, "connecting alone never waits for an answer")
        try connection.setAnswers(.claude, true)
        try connection.setAnswers(.claude, true)
        #expect(try handlers().count == 3)
        let waiting = try #require(try handlers().last)
        // An async hook couldn't answer, and Claude must be able to end it.
        #expect(waiting["async"] == nil && waiting["timeout"] as? Int == 610)
        let command = try #require(waiting["command"] as? String)
        #expect(command.contains("exec ") && command.contains("agent-ask claude") && !command.contains(home.path))
        try connection.setAnswers(.claude, false)
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary
        let before = try JSONSerialization.jsonObject(with: connected) as? NSDictionary
        #expect(after != nil && after == before)
        try connection.setAnswers(.claude, true)
        try connection.disconnect(.claude)
        let left = try handlers().map { $0["command"] as? String }
        #expect(left == ["theirs"])
        #expect(throws: (any Error).self) { try connection.setAnswers(.codex, true) }
    }

    private func connectionForBothDisconnects() throws {
        let codex = try Data(contentsOf: settings(.codex))
        try service.disconnect(.claude)
        try #expect(Data(contentsOf: settings(.codex)) == codex)
        try #expect(fm.destinationOfSymbolicLink(atPath: link.path) == cli.path)
        try service.disconnect(.codex)
        try service.disconnect(.codex)
        try #expect(backups(settings(.codex)).count == 1)
    }

    @Test func testOrderedRoundTripWithExistingHooksAndConcurrentAdditions() throws {
        let original = #"""
        {
          "z:key": {"escaped":"[},\" ]", "big":123456789012345678901234567890},
          "hooks": {
            "Stop":[{"matcher":"x","hooks":[{"type":"command","command":"first"}]},
                    {"hooks":[{"type":"command","command":"second"}]}],
            "OtherEvent":[{"untouched":true}]
          },
          "a": ["last", null]
        }
        """#
        for provider in [AgentProvider.claude, .codex] {
            let file = settings(provider)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
            try Data(original.utf8).write(to: file)
            try service.connect(provider)
            let backup = try #require(backups(file).first)
            try #expect(String(contentsOf: backup) == original)
            try #expect(fm.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int == 0o600)
            let edited = try String(contentsOf: file).replacingOccurrences(of: "second", with: "second-edited")
            try Data(edited.utf8).write(to: file)
            try service.disconnect(provider)
            let final = try String(contentsOf: file)
            try #expect(backups(file).count == 2)
            let expected = original.replacingOccurrences(of: "second", with: "second-edited")
            let target = try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary
            let actual = try JSONSerialization.jsonObject(with: Data(final.utf8)) as? NSDictionary
            #expect(target == actual)
            let order = ["z:key", "123456789012345678901234567890", "first", "second-edited", "OtherEvent", "last"]
            let indexes = try order.map { try #require(final.range(of: $0)?.lowerBound) }
            #expect(indexes == indexes.sorted())
        }
    }

    @Test func testMalformedSettingsAreNeverOverwrittenOrBackedUp() throws {
        let file = settings(.claude)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
        for bad in ["", "{", "[]", #"{"hooks":[]}"#, #"{"hooks":{},"hooks":{}}"#,
                    #"{"hooks":{"Stop":[{}]}}"#, #"{"hooks":{"Stop":"x"}}"#] {
            try Data(bad.utf8).write(to: file)
            #expect(throws: (any Error).self) { try service.connect(.claude) }
            #expect(throws: (any Error).self) { try service.disconnect(.claude) }
            try #expect(String(contentsOf: file) == bad)
            #expect(!fm.fileExists(atPath: link.path))
            try #expect(backups(file).count == 0)
        }
    }

    @Test func testUnsafeSettingsAndCommandLocationAreRefused() throws {
        let file = settings(.codex)
        let folder = file.deletingLastPathComponent()
        try fm.createSymbolicLink(at: folder, withDestinationURL: home)
        #expect(throws: (any Error).self) { try service.connect(.codex) }
        try fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let other = home.appendingPathComponent("other")
        try Data("{}".utf8).write(to: other)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        #expect(throws: (any Error).self) { try service.connect(.codex) }
        #expect(throws: (any Error).self) { try service.disconnect(.codex) }
        try fm.removeItem(at: file)
        try fm.linkItem(at: other, to: file)
        #expect(throws: (any Error).self) { try service.connect(.codex) }
        try fm.removeItem(at: file)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(throws: (any Error).self) { try service.connect(.codex) }
        #expect(!fm.fileExists(atPath: file.path))
        try #expect(fm.destinationOfSymbolicLink(atPath: link.path) == other.path)
        try #expect(String(contentsOf: other) == "{}")
    }

    @Test @MainActor func openingRequiresTheOriginalRegularApplication() {
        let start = Date()
        var row = AgentRow(id: "test", provider: .claude, session: "s", project: "Example",
                           title: nil, detail: "Working", state: .working, since: start, owner: 42,
                           application: nil, tty: "/dev/ttys001")
        #expect(!AgentOpen.open(row))
        #expect(!AgentOpen.matches(row, pid: 108, bundle: "com.anthropic.claudefordesktop", launched: nil))
        row.applicationPID = 108
        #expect(AgentOpen.matches(row, pid: 108, bundle: "com.microsoft.VSCode", launched: start - 10))
        #expect(!AgentOpen.matches(row, pid: 109, bundle: "com.microsoft.VSCode", launched: start - 10))
        #expect(!AgentOpen.matches(row, pid: 108, bundle: "com.microsoft.VSCode", launched: start + 1))
        let terminal = AgentRow(id: "test", provider: .codex, session: "s", project: "Example",
                                title: nil, detail: "Working", state: .working, since: start, owner: 42,
                                application: "com.apple.Terminal", tty: "/dev/ttys001", applicationPID: 88)
        #expect(AgentOpen.matches(terminal, pid: 88, bundle: "com.apple.Terminal", launched: start - 10))
        #expect(!AgentOpen.matches(terminal, pid: 89, bundle: "com.apple.Terminal", launched: start - 10))
        #expect(!AgentOpen.matches(terminal, pid: 88, bundle: "com.openai.codex", launched: start - 10))
    }

    @Test func testOnlyValidatedDesktopThreadsAndTerminalTabsHaveExactDestinations() {
        let id = UUID().uuidString.lowercased()
        let codex = "com.openai.codex"
        #expect(AgentOpen.threadURL(provider: .codex, application: codex, session: id)?.absoluteString == "codex://threads/" + id)
        #expect(AgentOpen.threadURL(provider: .claude, application: codex, session: id) == nil)
        #expect(AgentOpen.threadURL(provider: .codex, application: nil, session: id) == nil)
        #expect(AgentOpen.threadURL(provider: .codex, application: codex, session: id + "/extra") == nil)
        let claude = "com.anthropic.claudefordesktop", made = "local_00000000-1111-4222-8333-444444444444"
        #expect(AgentOpen.threadURL(provider: .claude, application: claude, session: id, conversation: made)?.absoluteString
            == "claude://claude.ai/epitaxy/" + made)
        // Never guess one from the session ID that Claude Code uses itself.
        #expect(AgentOpen.threadURL(provider: .claude, application: claude, session: id) == nil)
        for bad in ["last", "local_" + id + "/..", "local_" + id + "?x=1", "local_" + id.uppercased(), id] {
            #expect(AgentOpen.threadURL(provider: .claude, application: claude, session: id, conversation: bad) == nil)
        }
        for app in ["com.apple.Terminal", "com.microsoft.VSCode", codex, nil] {
            #expect(AgentOpen.threadURL(provider: .claude, application: app, session: id, conversation: made) == nil)
        }
        #expect(AgentOpen.threadURL(provider: .codex, application: claude, session: id, conversation: made) == nil)
        let tty = "/dev/ttys123"
        for app in ["com.apple.Terminal", "com.googlecode.iterm2"] {
            #expect(AgentOpen.tabScript(application: app, tty: tty)?.contains(tty) == true)
            #expect(AgentOpen.tabScript(application: app, tty: tty + "\"") == nil)
            #expect(AgentOpen.tabScript(application: app, tty: "/dev/ttys12;") == nil)
            #expect(AgentOpen.tabScript(application: app, tty: nil) == nil)
        }
        #expect(AgentOpen.tabScript(application: codex, tty: tty) == nil)
    }
}
