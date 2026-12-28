import Foundation
import Testing
@testable import ArriveIPC

/// Shapes captured from ZCode 0.16.9 and OpenCode 1.4.3 and 2.4.3 with a
/// made-up model.
struct MoreAgentsTests {
    private func packet(_ json: String, _ provider: AgentProvider, _ origin: AgentOrigin = AgentOrigin()) -> AgentPacket? {
        AgentPacket.extract(Data(json.utf8), provider: provider, origin: origin)
    }

    @Test func readsAZCodeToolCallAndKeepsNothingPrivate() throws {
        let row = try #require(packet(#"""
        {"cwd":"/Users/me/Code/acme","hookEventName":"PreToolUse","mode":"yolo","sessionId":"sess_1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d",
         "toolCallId":"call_1","toolInput":{"command":"echo private"},"turnId":"turn_6b7c8d9e-0f1a-4b2c-9d3e-4f5a6b7c8d9e",
         "hook_event_name":"PreToolUse","session_id":"sess_1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d",
         "transcript_path":"/var/folders/private","tool_name":"Bash","tool_input":{"command":"echo private"},"tool_use_id":"call_1"}
        """#, .zcode))
        #expect(row.project == "acme" && row.tool == "Bash" && row.request == "call_1")
        // Hooks run on their own, so the turn is what keeps them in order.
        #expect(row.turn == "turn_6b7c8d9e-0f1a-4b2c-9d3e-4f5a6b7c8d9e")
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
    }

    @Test func acceptsOnlyTheEventsEachAgentSends() {
        func sends(_ event: String, _ provider: AgentProvider) -> Bool {
            packet(#"{"session_id":"s1","hook_event_name":"\#(event)"}"#, provider) != nil
        }
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "PostToolUseFailure", "Stop"] {
            #expect(sends(event, .zcode), "\(event)")
        }
        for event in ["Interrupt", "SubagentStart", "Notification", "SessionEnd"] { #expect(!sends(event, .zcode), "\(event)") }
        for event in ["UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "SubagentStart", "SubagentStop",
                      "Stop", "StopFailure", "Interrupt"] {
            #expect(sends(event, .opencode), "\(event)")
        }
        for event in ["Notification", "Elicitation", "TaskCreated"] { #expect(!sends(event, .opencode), "\(event)") }
    }

    @Test func findsTheProcessAndAppBehindEachAgent() {
        // `zcode` in Terminal is a Node script. The shell in between isn't it.
        var cli = AgentOrigin()
        cli.inspect(30, path: "/bin/sh", provider: .zcode) { _ in nil }
        cli.inspect(29, path: "/opt/homebrew/Cellar/node/25.2.1/bin/node", provider: .zcode) { _ in nil }
        cli.inspect(28, path: "/bin/zsh", provider: .zcode) { _ in nil }
        cli.inspect(27, path: "/Terminal.app/Contents/MacOS/Terminal", provider: .zcode) { _ in "com.apple.Terminal" }
        #expect(cli.owner == 29 && cli.application == "com.apple.Terminal" && cli.applicationPID == 27)

        var app = AgentOrigin()
        app.inspect(12, path: "/Applications/ZCode.app/Contents/Frameworks/ZCode Helper.app/Contents/MacOS/ZCode Helper", provider: .zcode) { _ in nil }
        app.inspect(11, path: "/Applications/ZCode.app/Contents/MacOS/ZCode", provider: .zcode) { _ in "dev.zcode.app" }
        #expect(app.owner == 12 && app.application == "dev.zcode.app" && app.applicationPID == 11)

        var service = AgentOrigin()
        service.inspect(9, path: "/Users/me/Library/Application Support/ai.opencode.desktop/cli/2.4.3-arm64/opencode-cli", provider: .opencode) { _ in nil }
        service.inspect(8, path: "/Applications/OpenCode.app/Contents/MacOS/OpenCode", provider: .opencode) { _ in "ai.opencode.desktop" }
        #expect(service.owner == 9 && service.application == "ai.opencode.desktop" && service.applicationPID == 8)

        var terminal = AgentOrigin()
        terminal.inspect(9, path: "/opt/homebrew/Cellar/opencode/1.4.3/bin/opencode", provider: .opencode) { _ in nil }
        terminal.inspect(7, path: "/iTerm.app/Contents/MacOS/iTerm2", provider: .opencode) { _ in "com.googlecode.iterm2" }
        #expect(terminal.owner == 9 && terminal.application == "com.googlecode.iterm2")

        // Node only stands for ZCode.
        var codex = AgentOrigin()
        codex.inspect(9, path: "/bin/node", provider: .codex) { _ in nil }
        #expect(codex.owner == 0)
    }
}
