@testable import ArriveIPC
import Foundation
import Testing
@testable import Arrive

final class ClaudeStatusLineTests {
    private let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
    private let fm = FileManager.default
    private var settings: URL { root.appendingPathComponent(".claude/settings.json") }
    private var service: AgentConnection {
        let folder = ProcessInfo.processInfo.environment["ARRIVE_BUILD_DIR"] ?? ".build/debug"
        let cli = URL(fileURLWithPath: folder).appendingPathComponent("arrivectl").standardizedFileURL
        return AgentConnection(home: root, executable: cli)
    }

    init() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
    }

    deinit { try? fm.removeItem(at: root) }

    private func store(_ command: String) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "statusLine": ["type": "command", "command": command, "padding": 2] as [String: Any],
            "unrelated": true
        ])
        try data.write(to: settings)
    }

    private func line() throws -> [String: Any]? {
        let data = try Data(contentsOf: settings)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return object["statusLine"] as? [String: Any]
    }

    private func run(_ command: String, input: Data, status: Int32) throws -> Data {
        let process = Process(), reader = Pipe(), writer = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": root.path, "ARRIVE_HOME": root.path, "PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = root
        process.standardInput = reader
        process.standardOutput = writer
        process.standardError = errors
        try process.run()
        try reader.fileHandleForWriting.write(contentsOf: input)
        try reader.fileHandleForWriting.close()
        let output = try writer.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        #expect(process.terminationStatus == status)
        #expect(try errors.fileHandleForReading.readToEnd()?.isEmpty != false)
        return output ?? Data()
    }

    @Test func wrapsOnlyOnOptInAndRestoresOnDisconnect() throws {
        let original = "printf '%s\\n' 'existing line'; /bin/cat; exit 7 # preserve trailing comment"
        try store(original)
        let connection = service
        try connection.connect(.claude)
        #expect(try line()?["command"] as? String == original)
        let before = try Data(contentsOf: settings)
        try connection.setClaudeUsage(true)
        let wrapper = try #require(try line()?["command"] as? String)
        #expect(wrapper.contains("claude-usage --forward"))
        #expect(try line()?["padding"] as? Int == 2)
        let copies = try fm.contentsOfDirectory(at: settings.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        let backups = try copies.filter { $0.pathExtension == "bak" }.map { try Data(contentsOf: $0) }
        #expect(backups.contains(before))
        let input = Data("{\"literal\":\"$(echo example)\"}\n".utf8)
        let expected = Data("existing line\n".utf8) + input
        #expect(try run(wrapper, input: input, status: 7) == expected)
        try connection.setClaudeUsage(true)
        #expect(try line()?["command"] as? String == wrapper)
        try connection.setClaudeUsage(false)
        #expect(try line()?["command"] as? String == original)
        try connection.setClaudeUsage(true)
        try connection.disconnect(.claude)
        #expect(try line()?["command"] as? String == original)
        #expect(try line()?["padding"] as? Int == 2)
        #expect(try String(contentsOf: settings, encoding: .utf8).contains("unrelated"))
    }

    @Test func noOriginalIsSilentAndNeverRestoresOverAnEdit() throws {
        try service.connect(.claude)
        #expect(try line() == nil)
        try service.setClaudeUsage(true)
        let command = try #require(try line()?["command"] as? String)
        #expect(try run(command, input: Data("{}".utf8), status: 0).isEmpty)
        try service.setClaudeUsage(false)
        #expect(try line() == nil)
        try service.setClaudeUsage(true)
        try store("echo changed")
        try service.disconnect(.claude)
        #expect(try line()?["command"] as? String == "echo changed")
    }

    @Test func invalidLineIsPreservedAndMissingFilterStillFeedsTheUserCommand() throws {
        let invalid = Data(#"{"statusLine":{"type":"unknown","command":123}}"#.utf8)
        try invalid.write(to: settings)
        #expect(throws: (any Error).self) { try service.setClaudeUsage(true) }
        #expect(try Data(contentsOf: settings) == invalid)
        try store("/bin/cat")
        try service.setClaudeUsage(true)
        let wrapper = try #require(try line()?["command"] as? String)
        try fm.removeItem(at: root.appendingPathComponent("Library/Application Support/Arrive/arrivectl"))
        let input = Data("status data".utf8)
        #expect(try run(wrapper, input: input, status: 0) == input)
    }

    @Test func arrivesOwnWorkNeverHoldsUpTheUsersCommand() throws {
        try store("/bin/cat >/dev/null; echo done")
        try service.setClaudeUsage(true)
        let wrapper = try #require(try line()?["command"] as? String)
        let process = Process(), reader = Pipe(), writer = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", wrapper]
        process.environment = ["HOME": root.path, "ARRIVE_HOME": root.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = reader
        process.standardOutput = writer
        try process.run()
        // Close to the size limit, so reading the limits takes Arrive a while.
        let padding = String(repeating: "[],", count: 340_000)
        try reader.fileHandleForWriting.write(contentsOf: Data(#"{"padding":[\#(padding)0]}"#.utf8))
        try reader.fileHandleForWriting.close()
        #expect(writer.fileHandleForReading.availableData == Data("done\n".utf8))
        let answered = ContinuousClock.now
        process.waitUntilExit()
        let rest = answered.duration(to: .now)
        // Arrive was still reading when the user's command had finished. That
        // takes about 10 ms here. If it blocked the command, it is under 1 ms.
        #expect(rest > .milliseconds(3), "\(rest)")
    }

    @Test(arguments: [
        #"{"type":"command","command":"\"$HOME/Library/Application Support/Arrive/arrivectl\" claude-usage | tee log"}"#,
        #"{"type":"command","command":"\"$HOME/Library/Application Support/Arrive/arrivectl\" claude-usage >/dev/null 2>&1 || :","padding":3}"#
    ]) @MainActor func disconnectAlwaysRemovesHooksAndLeavesAnOddStatusLine(odd: String) async throws {
        try service.connect(.claude)
        let hooked = try String(contentsOf: settings, encoding: .utf8)
        #expect(hooked.contains("agent-hook claude"))
        try Data(("{\"statusLine\": " + odd + ", " + hooked.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst()).utf8)
            .write(to: settings)
        let expected = try JSONSerialization.jsonObject(with: Data(odd.utf8)) as? NSDictionary

        let suite = "ArriveOddStatus-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(["claude"], forKey: "agentProviders")
        defaults.set(["claude"], forKey: "agentUsageProviders")
        let hub = AgentHub(defaults: defaults, connection: service)
        defer { hub.stop(); defaults.removePersistentDomain(forName: suite) }
        hub.configure(.claude)
        for _ in 0..<100 where hub.busy { try await Task.sleep(for: .milliseconds(20)) }
        #expect(hub.enabled.isEmpty && hub.usage.enabled.isEmpty && !hub.busy)
        #expect(hub.issue == "Claude is disconnected. Its status line has changes Arrive didn’t make, so Arrive left it alone.")
        #expect(try line() as NSDictionary? == expected)
        #expect(try !String(contentsOf: settings, encoding: .utf8).contains("agent-hook"))
    }

    @MainActor @Test func setupExplainsAMissingClaudeReading() throws {
        let suite = "ArriveNoReading-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(["claude"], forKey: "agentProviders")
        let hub = AgentHub(defaults: defaults, connection: service)
        defer { hub.stop(); defaults.removePersistentDomain(forName: suite) }
        #expect(hub.usageNote(.claude).hasPrefix("Backs up Claude’s settings"))
        hub.usage.configure([.claude])
        #expect(hub.usageNote(.claude) == "No reading yet. Claude in Terminal sends one after its first reply.")
        // A reading below the weekly display threshold still counts as one.
        hub.usage.receive(.claude, UsageSnapshot(fiveHour: nil, weekly: UsageWindow(usedPercent: 12, resetsAt: .now + 90)))
        #expect(hub.usage.rows.isEmpty && hub.usageNote(.claude).hasPrefix("Backs up Claude’s settings"))
        #expect(hub.usageNote(.codex).hasPrefix("Checks with Codex"))
    }

    @MainActor @Test func optedInStatusLineReachesOnlyTheSampleProfile() async throws {
        let suite = "ArriveClaudeLimits-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let hub = AgentHub(defaults: defaults, connection: service)
        let paths = try HubPaths(directory: root)
        defer { hub.stop(); defaults.removePersistentDomain(forName: suite) }
        hub.start(paths)
        func settle() async throws {
            for _ in 0..<100 where hub.busy { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!hub.busy && hub.issue == nil)
        }
        hub.configure(.claude)
        try await settle()
        #expect(hub.usage.enabled.isEmpty)
        hub.setUsage(.claude, enabled: true)
        try await settle()
        let wrapper = try #require(try line()?["command"] as? String)
        let reset = Int(Date().timeIntervalSince1970) + 90
        let input = Data("""
        {"rate_limits":{"five_hour":{"used_percentage":55.5,"resets_at":\(reset)}}}
        """.utf8)
        #expect(try run(wrapper, input: input, status: 0).isEmpty)
        for _ in 0..<50 where hub.usage.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(hub.usage.rows.first?.fiveHour?.usedPercent == 55.5 && hub.rows.isEmpty)
        #expect(defaults.stringArray(forKey: "agentUsageProviders") == ["claude"])
        hub.configure(.claude)
        try await settle()
        #expect(hub.usage.rows.isEmpty && hub.usage.enabled.isEmpty)
        #expect(try line() == nil)
    }
}
