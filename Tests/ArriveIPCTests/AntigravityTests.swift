import Foundation
import Testing
@testable import ArriveIPC

/// Payloads written after the examples at antigravity.google/docs/hooks,
/// read on 27 December 2026. Not captured from the running app.
struct AntigravityTests {
    private let id = "ec33ebf9-0cba-4100-8142-c61503f6c587"
    private let other = "0a1b2c3d-0cba-4100-8142-c61503f6c587"

    private func packet(_ event: String, _ fields: String = "", conversation: String? = nil, root: String? = nil) -> AgentPacket? {
        let json = #"""
        {\#(fields.isEmpty ? "" : fields + ",")"hookEventName":"\#(event)","cwd":"/Users/me/acme","conversationId":"\#(conversation ?? id)",
         \#(root.map { #""rootConversationId":"\#($0)","# } ?? "")"workspacePaths":["/Users/me/acme"],
         "transcriptPath":"~/.gemini/antigravity/brain/private/transcript.jsonl","artifactDirectoryPath":"~/private",
         "modelName":"gemini-3.6-flash-medium","lastUserInput":"Fix the failing unit test\nprivate second line"}
        """#
        return AgentPacket.extract(Data(json.utf8), provider: .antigravity, origin: AgentOrigin())
    }

    @Test func theFirstModelCallIsAPromptAndLaterOnesAreWork() throws {
        let first = try #require(packet("PreInvocation", #""invocationNum":0,"initialNumSteps":1"#))
        #expect(first.event == "UserPromptSubmit" && first.session == id && first.project == "acme")
        #expect(first.title == "Fix the failing unit test" && first.helper == nil)
        let later = try #require(packet("PreInvocation", #""invocationNum":3,"initialNumSteps":10"#, root: id))
        #expect(later.event == "Working" && later.helper == nil)
        for row in [first, later] {
            #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
        }
    }

    @Test func toolCallsKeepTheirNameAndNumberOnly() throws {
        let call = #""toolCall":{"id":"toolu_01","name":"run_command","args":{"CommandLine":"echo private"}},"stepIdx":19"#
        let before = try #require(packet("PreToolUse", call))
        #expect(before.event == "PreToolUse" && before.tool == "Bash" && before.request == "toolu_01")
        let after = try #require(packet("PostToolUse", call + #","result":"private output","error":"""#))
        #expect(after.event == "PostToolUse" && after.request == "toolu_01")
        for row in [before, after] {
            #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
        }
        let question = try #require(packet("PreToolUse", #""toolCall":{"id":"toolu_02","name":"ask_question","args":{}}"#))
        #expect(question.tool == "AskUserQuestion")
        let unknown = try #require(packet("PreToolUse", #""toolCall":{"id":"toolu_03","name":"mcp_private_tool","args":{}}"#))
        #expect(unknown.tool == nil)
    }

    @Test(arguments: [("NO_TOOL_CALL", "Stop"), ("TERMINAL_STEP_TYPE", "Stop"), ("INJECTED_RESPONSE", "Stop"), ("SOMETHING_NEW", "Stop"),
                      ("ERROR", "StopFailure"), ("USER_CANCELED", "Interrupt"), ("MAX_INVOCATIONS", "Interrupt"),
                      ("MAX_TOKEN_BUDGET_EXCEEDED", "Interrupt")])
    func theEndSaysHowItEnded(_ reason: String, _ event: String) {
        #expect(packet("Stop", #""executionNum":0,"terminationReason":"\#(reason)","error":"private","fullyIdle":true"#)?.event == event)
    }

    @Test func aHelperBelongsToItsMainConversation() throws {
        let start = try #require(packet("PreInvocation", #""invocationNum":0"#, conversation: other, root: id))
        #expect(start.event == "SubagentStart" && start.session == id && start.helper == other && start.title == nil)
        #expect(packet("PreInvocation", #""invocationNum":2"#, conversation: other, root: id) == nil)
        let tool = try #require(packet("PreToolUse", #""toolCall":{"id":"t1","name":"read_file"}"#, conversation: other, root: id))
        #expect(tool.session == id && tool.helper == other && tool.tool == "Read")
        #expect(packet("Stop", #""terminationReason":"ERROR""#, conversation: other, root: id)?.event == "SubagentStop")
    }

    /// Antigravity never says that it waits for an approval, so neither may Arrive.
    @Test func nothingItSendsCanBecomeAnApproval() {
        #expect(!AgentPacket.events(for: .antigravity).contains("PermissionRequest"))
        #expect(!AgentPacket.events(for: .antigravity).contains("Notification"))
        for event in ["PermissionRequest", "Notification", "PostInvocation", "Made up"] { #expect(packet(event) == nil) }
        #expect(AgentPacket.extract(Data(#"{"hookEventName":"Stop"}"#.utf8), provider: .antigravity, origin: AgentOrigin()) == nil)
    }

    @Test func findsTheServerAndTheAppBehindIt() {
        var app = AgentOrigin()
        app.inspect(30, path: "/bin/sh", provider: .antigravity) { _ in nil }
        app.inspect(20, path: "/Applications/Antigravity.app/Contents/Resources/bin/language_server", provider: .antigravity) { _ in nil }
        app.inspect(10, path: "/Applications/Antigravity.app/Contents/MacOS/Antigravity", provider: .antigravity) { _ in "com.google.antigravity" }
        #expect(app.owner == 20 && app.application == "com.google.antigravity" && app.applicationPID == 10)

        var cli = AgentOrigin()
        cli.inspect(20, path: "/Users/me/.local/bin/agy", provider: .antigravity) { _ in nil }
        cli.inspect(19, path: "/bin/zsh", provider: .antigravity) { _ in nil }
        cli.inspect(10, path: "/Terminal.app/Contents/MacOS/Terminal", provider: .antigravity) { _ in "com.apple.Terminal" }
        #expect(cli.owner == 20 && cli.application == "com.apple.Terminal")
    }
}
