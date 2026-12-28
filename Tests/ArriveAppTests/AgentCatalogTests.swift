import ArriveIPC
import Foundation
import Testing
@testable import Arrive

/// What Arrive wrote for the first four agents before they shared one table
/// (3259483). Nobody who connected one may have to do it again.
struct AgentCatalogTests {
    @Test(arguments: [AgentProvider.claude, .codex, .zcode])
    func theFirstAgentsKeepTheirExactSettings(_ provider: AgentProvider) throws {
        let home = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try AgentConnection(home: home, executable: URL(fileURLWithPath: "/usr/bin/true")).connect(provider)

        let common = ["Interrupt", "PermissionRequest", "PostToolUse", "PreToolUse", "SessionEnd", "SessionStart",
                      "Stop", "SubagentStart", "SubagentStop", "UserPromptSubmit"]
        let (file, events): (String, [String]) = switch provider {
        case .claude: (".claude/settings.json", (common + ["Elicitation", "ElicitationResult", "Notification", "PermissionDenied",
                                                           "PostToolUseFailure", "StopFailure", "TaskCompleted", "TaskCreated"]).sorted())
        case .codex: (".codex/hooks.json", common)
        default: (".zcode/cli/config.json", ["PermissionRequest", "PostToolUse", "PostToolUseFailure", "PreToolUse", "SessionStart",
                                             "Stop", "UserPromptSubmit"])
        }
        let command = #""command":"\"$HOME/Library/Application Support/Arrive/arrivectl\" agent-hook "# + provider.rawValue + #" >/dev/null 2>&1 || :""#
        let lines = events.map { event in
            let handler = provider == .zcode ? command + #","timeoutMs":1000,"type":"command""#
                : (["Interrupt", "SessionEnd"].contains(event) ? "" : #""async":true,"#) + command + #","timeout":1,"type":"command""#
            return #""\#(event)": [{"hooks":[{\#(handler)}]}]"#
        }
        let hooks = "{\n  " + lines.joined(separator: ",\n  ") + "\n}"
        let expected = provider == .zcode ? "{\n  \"hooks\": {\n  \"enabled\": true,\n  \"events\": \(hooks)\n}\n}\n"
            : "{\n  \"hooks\": \(hooks)\n}\n"
        #expect(try String(contentsOf: home.appendingPathComponent(file), encoding: .utf8) == expected)
    }

    @Test func everyAgentIsCompleteAndTellsNoTwoApart() {
        let all = AgentProvider.allCases.map(\.info)
        #expect(Set(all.map(\.name)).count == all.count)
        let apps = all.flatMap(\.apps).map(\.id)
        #expect(Set(apps).count == apps.count)
        for info in all {
            #expect(!info.commands.isEmpty && !info.hooks.isEmpty && info.nextStep.hasSuffix("."), "\(info.name)")
            #expect(Set(info.hooks.map(\.name)).count == info.hooks.count, "\(info.name)")
        }
    }
}
