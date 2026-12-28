import Foundation
import Testing
@testable import Arrive
@testable import ArriveIPC

final class MoreAgentsConnectionTests {
    private let home = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
    private let fm = FileManager.default
    private var service: AgentConnection { AgentConnection(home: home, executable: URL(fileURLWithPath: "/usr/bin/true")) }
    private var zcode: URL { home.appendingPathComponent(".zcode/cli/config.json") }
    private var plugin: URL { home.appendingPathComponent(".config/opencode/plugins/arrive.js") }

    init() throws {
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
    }

    deinit { try? fm.removeItem(at: home) }

    private func write(_ text: String, to file: URL) throws {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func object(_ file: URL) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)
    }

    private func names(beside file: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted()
    }

    @Test func zcodeHooksAreAddedTurnedOnAndRemovedAgain() throws {
        try service.disconnect(.zcode)
        #expect(!fm.fileExists(atPath: home.appendingPathComponent(".zcode").path))
        try service.connect(.zcode)
        let first = try Data(contentsOf: zcode)
        let hooks = try #require(object(zcode)["hooks"] as? [String: Any])
        // ZCode ignores every hook until this is on.
        #expect(hooks["enabled"] as? Bool == true)
        let events = try #require(hooks["events"] as? [String: [[String: [[String: Any]]]]])
        #expect(Set(events.keys) == AgentPacket.events(for: .zcode))
        for groups in events.values {
            let handler = try #require(groups.first?["hooks"]?.first)
            #expect(handler["type"] as? String == "command" && handler["timeoutMs"] as? Int == 1000)
            // In the background they overtake each other.
            #expect(handler["async"] == nil)
            #expect(try #require(handler["command"] as? String).contains(#"arrivectl" agent-hook zcode"#))
        }
        try service.connect(.zcode)
        #expect(try Data(contentsOf: zcode) == first)
        try service.disconnect(.zcode)
        #expect(try object(zcode) == [:])
    }

    @Test func zcodeKeepsOtherSettingsAndHooks() throws {
        let original = #"{"model":"a/b","hooks":{"enabled":true,"timeoutMs":9,"events":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]}]}},"ui":{"theme":"dark"}}"#
        try write(original, to: zcode)
        try service.connect(.zcode)
        #expect(try String(contentsOf: zcode, encoding: .utf8).contains("mine"))
        try service.disconnect(.zcode)
        let expected = try JSONSerialization.jsonObject(with: Data(original.utf8)) as? NSDictionary
        #expect(try object(zcode) == expected)
        #expect(try names(beside: zcode).filter { $0.hasSuffix(".bak") }.count == 2)
    }

    /// One switch covers every hook in the file, so turning it on for Arrive
    /// would also start commands somebody had turned off.
    @Test func zcodeNeverTurnsOnSomebodyElsesHooks() throws {
        for off in [#""enabled":false,"#, ""] {
            let original = #"{"hooks":{\#(off)"events":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]}]}}}"#
            try write(original, to: zcode)
            let error = #expect(throws: (any Error).self) { try service.connect(.zcode) }
            #expect((error as? LocalizedError)?.errorDescription?.contains("ZCode") == true)
            #expect(try String(contentsOf: zcode, encoding: .utf8) == original)
            #expect(try names(beside: zcode) == ["config.json"])
        }
        try write(#"{"hooks":{"enabled":false}}"#, to: zcode)
        try service.connect(.zcode)
        #expect((try object(zcode)["hooks"] as? [String: Any])?["enabled"] as? Bool == true)
    }

    @Test func openCodeGetsOnePluginFileAndLosesOnlyThatFile() throws {
        try service.disconnect(.opencode)
        #expect(!fm.fileExists(atPath: home.appendingPathComponent(".config").path))
        let other = plugin.deletingLastPathComponent().appendingPathComponent("other.js")
        let config = home.appendingPathComponent(".config/opencode/opencode.json")
        try write("other", to: other)
        try write("{}", to: config)
        try service.connect(.opencode)
        #expect(try String(contentsOf: plugin, encoding: .utf8) == OpenCodePlugin.source)
        #expect(try fm.attributesOfItem(atPath: plugin.path)[.posixPermissions] as? Int == 0o600)
        #expect(fm.fileExists(atPath: home.appendingPathComponent("Library/Application Support/Arrive/arrivectl").path))
        try service.connect(.opencode)
        #expect(try names(beside: plugin) == ["arrive.js", "other.js"])
        try service.disconnect(.opencode)
        #expect(try names(beside: plugin) == ["other.js"])
        #expect(try String(contentsOf: config, encoding: .utf8) == "{}")
        try service.disconnect(.opencode)
    }

    @Test func openCodeUpdatesItsOwnOldPluginAndLeavesSomebodyElsesAlone() throws {
        try write("export default {}", to: plugin)
        #expect(throws: (any Error).self) { try service.connect(.opencode) }
        #expect(throws: (any Error).self) { try service.disconnect(.opencode) }
        #expect(try String(contentsOf: plugin, encoding: .utf8) == "export default {}")

        let old = OpenCodePlugin.marker + "\nold version or one with edits"
        try write(old, to: plugin)
        try service.connect(.opencode)
        #expect(try String(contentsOf: plugin, encoding: .utf8) == OpenCodePlugin.source)
        // OpenCode loads every .js file here, so a backup can't end in .js.
        let backup = try #require(names(beside: plugin).first { $0 != "arrive.js" })
        #expect(backup.hasSuffix(".bak"))
        #expect(try String(contentsOf: plugin.deletingLastPathComponent().appendingPathComponent(backup), encoding: .utf8) == old)
    }

    /// The plugin sees prompts and commands. It may only pass on what the
    /// row shows, and it can never answer or change anything in OpenCode.
    @Test func openCodePluginPassesOnOnlyWhatTheRowShows() {
        let source = OpenCodePlugin.source
        #expect(source.hasPrefix(OpenCodePlugin.marker + "\n"))
        for word in ["data.input", ".args", "resources", "patterns", ".text", ".reply(", "metadata", "fetch(", "console."] {
            #expect(!source.contains(word), "\(word)")
        }
    }

    /// Arrive may hang. OpenCode still has to quit at once.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/node")))
    func openCodeQuitsQuicklyEvenIfNothingAnswers() throws {
        let command = home.appendingPathComponent("Library/Application Support/Arrive/arrivectl")
        try write("#!/bin/sh\nexec sleep 3\n", to: command)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        try write(OpenCodePlugin.source, to: home.appendingPathComponent("arrive.mjs"))
        let script = home.appendingPathComponent("quit.mjs")
        try write(#"""
        import plugin from "./arrive.mjs"
        const client = { session: { get: async ({ path }) => ({ data: { id: path.id, directory: "/made/up" } }) } }
        const hooks = await plugin.server({ client })
        for (let i = 0; i < 20; i++) await hooks["tool.execute.before"]({ tool: "bash", sessionID: "s1", callID: "c" + i })
        await new Promise((done) => setTimeout(done, 200))
        process.exit(0)
        """#, to: script)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/node")
        process.arguments = [script.path]
        process.environment = ["HOME": home.path]
        let start = Date()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(Date().timeIntervalSince(start) < 2.5)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/node")))
    func openCodesListIsReportedWithoutItsText() throws {
        let command = home.appendingPathComponent("Library/Application Support/Arrive/arrivectl")
        try write("#!/bin/sh\ncat >> \"$HOME/list\"\n", to: command)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        try write(OpenCodePlugin.source, to: home.appendingPathComponent("arrive.mjs"))
        let script = home.appendingPathComponent("list.mjs")
        try write(#"""
        import plugin from "./arrive.mjs"
        const client = { session: { get: async ({ path }) => ({ data: { id: path.id, directory: "/made/up" } }) } }
        const hooks = await plugin.server({ client })
        const todos = [{ content: "private", status: "completed", priority: "high" }, { content: "private", status: "pending", priority: "low" }]
        await hooks.event({ event: { type: "todo.updated", properties: { sessionID: "s1", todos } } })
        await new Promise((done) => setTimeout(done, 500))
        process.exit(0)
        """#, to: script)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/node")
        process.arguments = [script.path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        let got = try Data(contentsOf: home.appendingPathComponent("list"))
        #expect(!String(decoding: got, as: UTF8.self).contains("private"))
        let packet = try #require(AgentPacket.extract(got, provider: .opencode, origin: AgentOrigin()))
        #expect(packet.steps == AgentSteps(done: 1, total: 2) && packet.session == "s1")
    }

    /// "opencode run" stops its whole process group right after the answer.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/node")))
    func openCodesLastReportSurvivesItsGroupBeingStopped() throws {
        let command = home.appendingPathComponent("Library/Application Support/Arrive/arrivectl")
        try write("#!/bin/sh\nsleep 0.3\ncat >> \"$HOME/got\"\n", to: command)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        try write(OpenCodePlugin.source, to: home.appendingPathComponent("arrive.mjs"))
        let script = home.appendingPathComponent("stop.mjs")
        try write(#"""
        import { spawn } from "node:child_process"
        if (process.argv[2]) {
          const { default: plugin } = await import("./arrive.mjs")
          process.on("SIGTERM", () => {})
          const client = { session: { get: async ({ path }) => ({ data: { id: path.id, directory: "/made/up" } }) } }
          const hooks = await plugin.server({ client })
          await hooks["tool.execute.before"]({ tool: "bash", sessionID: "s1", callID: "c1" })
          await new Promise((done) => setTimeout(done, 100))
          // This process leads a group of its own, so only that one is stopped.
          process.kill(-process.pid, "SIGTERM")
          await new Promise((done) => setTimeout(done, 600))
          process.exit(0)
        }
        spawn(process.execPath, [process.argv[1], "group"], { detached: true, stdio: "ignore" }).on("exit", () => process.exit(0))
        """#, to: script)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/node")
        process.arguments = [script.path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        let got = (try? String(contentsOf: home.appendingPathComponent("got"), encoding: .utf8)) ?? ""
        #expect(got.contains("PreToolUse"))
    }
}
