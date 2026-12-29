import Foundation
import Testing
@testable import ArriveIPC

/// Payloads written after each agent's own documentation, read on 27 December
/// 2026. None of these agents is installed on the Mac where this was made.
struct NewAgentPacketTests {
    private func packet(_ provider: AgentProvider, _ json: String) -> AgentPacket? {
        AgentPacket.extract(Data(json.utf8), provider: provider, origin: AgentOrigin())
    }

    private static let base = #""session_id":"s1","cwd":"/Users/me/acme","transcript_path":"/private/t.jsonl""#

    @Test(arguments: [
        (AgentProvider.qwen, "UserPromptSubmit"), (.qoder, "UserPromptSubmit"), (.droid, "UserPromptSubmit"),
        (.gemini, "BeforeAgent"), (.copilot, "UserPromptSubmit"), (.kimi, "UserPromptSubmit"),
    ])
    func aPromptGivesTheTaskItsNameAndNothingElse(_ provider: AgentProvider, _ event: String) throws {
        let row = try #require(packet(provider, #"{"hook_event_name":"\#(event)",\#(Self.base),"prompt":"Fix the failing test\nprivate line"}"#))
        #expect(row.event == "UserPromptSubmit" && row.title == "Fix the failing test" && row.project == "acme")
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
    }

    /// Codex 0.147 to 0.149, at least, also told hooks about the prompt of its own
    /// reviewer, as if it were the chat's next turn, and never that it ended.
    /// https://github.com/openai/codex/issues/40802
    @Test func codexsReviewerIsNotATurnOfTheChat() {
        let prompt = #""hook_event_name":"UserPromptSubmit","turn_id":"t2","prompt":"Made up",\#(Self.base)"#
        #expect(packet(.codex, #"{"model":"codex-auto-review",\#(prompt)}"#) == nil)
        #expect(packet(.codex, #"{"model":"made-up",\#(prompt)}"#)?.turn == "t2")
    }

    /// Its app asks for a suggested next message through the same hook.
    /// https://github.com/thedotmack/claude-mem/issues/4811
    @Test func codexsOwnRequestsAreNobodysTask() throws {
        func prompt(_ text: String, _ provider: AgentProvider = .codex) -> AgentPacket? {
            packet(provider, #"{"hook_event_name":"UserPromptSubmit","turn_id":"t2","prompt":"\#(text)",\#(Self.base)}"#)
        }
        let words = "This is an app-generated request for a suggested next user message. The user did not write this message."
        let own = try #require(prompt("\\n " + words))
        #expect(own.own == true && own.title == nil && own.turn == "t2" && own.valid)
        #expect(prompt(words, .qwen)?.own == nil)
        #expect(prompt("Why does it say: " + words)?.own == nil)
        #expect(prompt("Fix it")?.own == nil && prompt("Fix it")?.title == "Fix it")
    }

    @Test func codexsMemoryIsNobodysTask() {
        func at(_ folder: String, _ event: String = "UserPromptSubmit") -> AgentPacket? {
            packet(.codex, #"{"hook_event_name":"\#(event)","session_id":"s1","cwd":"\#(folder)","prompt":"Made up"}"#)
        }
        for folder in ["/Users/me/.codex/memories", "/Users/me/.codex/memories_v2/a"] {
            #expect(at(folder) == nil && at(folder, "PreToolUse") == nil && at(folder, "Stop") == nil)
        }
        for folder in ["/Users/me/.codex", "/Users/me/.codex/memories_old", "/Users/me/.codex/worktrees/a/acme", "/Users/me/memories"] {
            #expect(at(folder)?.event == "UserPromptSubmit")
        }
    }

    /// Kiro gives the prompt only in the environment, which Arrive doesn't read.
    @Test func kirosPromptHasNoName() throws {
        let row = try #require(packet(.kiro, #"{"hook_event_name":"userPromptSubmit",\#(Self.base)}"#))
        #expect(row.event == "UserPromptSubmit" && row.title == nil && row.project == "acme")
    }

    @Test(arguments: [
        (AgentProvider.qwen, "PreToolUse", "run_shell_command", "Bash"), (.qwen, "PreToolUse", "ask_user_question", "AskUserQuestion"),
        (.qwen, "PreToolUse", "write_file", "Write"), (.qoder, "PreToolUse", "Bash", "Bash"),
        (.droid, "PreToolUse", "Execute", "Bash"), (.droid, "PreToolUse", "Create", "Write"),
        (.gemini, "BeforeTool", "run_shell_command", "Bash"), (.gemini, "BeforeTool", "ask_user", "AskUserQuestion"),
        (.gemini, "BeforeTool", "replace", "Edit"), (.kimi, "PreToolUse", "Bash", "Bash"),
    ])
    func toolsGetArrivesNames(_ provider: AgentProvider, _ event: String, _ tool: String, _ ours: String) throws {
        let row = try #require(packet(provider, #"{"hook_event_name":"\#(event)",\#(Self.base),"tool_name":"\#(tool)","tool_input":{"command":"echo private"}}"#))
        #expect(row.event == "PreToolUse" && row.tool == ours)
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
    }

    @Test(arguments: [AgentProvider.qwen, .qoder, .kiro, .kimi])
    func theseSayThemselvesThatTheyAsk(_ provider: AgentProvider) {
        #expect(packet(provider, #"{"hook_event_name":"PermissionRequest",\#(Self.base),"tool_name":"Bash"}"#)?.event == "PermissionRequest")
    }

    /// The same request would otherwise count twice, once without its tool.
    @Test(arguments: [AgentProvider.qwen, .qoder])
    func aRequestIsReportedOnce(_ provider: AgentProvider) {
        #expect(packet(provider, #"{"hook_event_name":"Notification",\#(Self.base),"notification_type":"permission_prompt"}"#) == nil)
        #expect(packet(provider, #"{"hook_event_name":"Notification",\#(Self.base),"notification_type":"idle_prompt"}"#)?.reason == "idle_prompt")
    }

    @Test func othersSayItInANotification() {
        let droid = packet(.droid, #"{"hook_event_name":"Notification",\#(Self.base),"notification_type":"permission_prompt","message":"private"}"#)
        #expect(droid?.reason == "permission_prompt" && droid?.title == nil)
        let gemini = packet(.gemini, #"{"hook_event_name":"Notification",\#(Self.base),"notification_type":"ToolPermission","message":"private","details":{"command":"private"}}"#)
        #expect(gemini?.reason == "permission_prompt" && gemini?.title == nil)
        // Its notification alone keeps the other spelling, and has a title of its own.
        let copilot = packet(.copilot, #"{"hook_event_name":"Notification","sessionId":"s1","cwd":"/Users/me/acme","title":"Permission needed","notification_type":"permission_prompt"}"#)
        #expect(copilot?.session == "s1" && copilot?.reason == "permission_prompt" && copilot?.title == nil)
        #expect(packet(.copilot, #"{"hook_event_name":"Notification","sessionId":"s1","notification_type":"elicitation_dialog"}"#)?.reason == "elicitation_dialog")
        #expect(packet(.copilot, #"{"hook_event_name":"Notification","sessionId":"s1","notification_type":"shell_completed"}"#) == nil)
    }

    /// These come before the agent's own rules, so they would be a guess.
    @Test func nothingIsCalledAnApprovalBeforeItIsOne() {
        #expect(!AgentPacket.events(for: .copilot).contains("PermissionRequest"))
        #expect(!AgentPacket.events(for: .copilot).contains("PreToolUse"))
        #expect(!AgentPacket.events(for: .droid).contains("PermissionRequest"))
        #expect(!AgentPacket.events(for: .gemini).contains("PermissionRequest"))
    }

    @Test(arguments: [
        (AgentProvider.gemini, #""AfterAgent""#, "Stop"), (.copilot, #""Stop","stop_reason":"end_turn""#, "Stop"),
        (.copilot, #""ErrorOccurred","recoverable":false,"error":{"message":"private"}"#, "StopFailure"),
        (.qoder, #""QueryEnd","reason":"abort""#, "Interrupt"), (.qoder, #""QueryEnd","reason":"max_turns""#, "Interrupt"),
        (.qoder, #""QueryEnd","reason":"error""#, "StopFailure"), (.qwen, #""StopFailure""#, "StopFailure"),
        (.kimi, #""Interrupt","agent_id":"main""#, "Interrupt"), (.kimi, #""Stop","agent_id":"main""#, "Stop"),
        (.kiro, #""Stop""#, "Stop"), (.droid, #""Stop""#, "Stop"),
    ])
    func theEndSaysHowItEnded(_ provider: AgentProvider, _ event: String, _ ours: String) {
        #expect(packet(provider, #"{"hook_event_name":\#(event),\#(Self.base)}"#)?.event == ours)
    }

    @Test func whatEndsNothingIsLeftOut() {
        #expect(packet(.qoder, #"{"hook_event_name":"QueryEnd","reason":"end_turn",\#(Self.base)}"#) == nil)
        #expect(packet(.copilot, #"{"hook_event_name":"ErrorOccurred","recoverable":true,\#(Self.base)}"#) == nil)
    }

    /// Kimi says how a request ended.
    @Test func kimisAnswerEndsTheRequest() {
        #expect(packet(.kimi, #"{"hook_event_name":"PermissionResult",\#(Self.base),"tool_name":"Bash"}"#)?.event == "PermissionDenied")
    }

    /// Nothing says reliably when these helpers end. Their work counts for the
    /// main conversation, their own end doesn't end it.
    @Test(arguments: [AgentProvider.kimi, .kiro, .copilot, .qoder])
    func aHelpersWorkCountsForItsConversation(_ provider: AgentProvider) throws {
        let tool = try #require(packet(provider, #"{"hook_event_name":"PostToolUse",\#(Self.base),"agent_id":"h1","tool_name":"Bash"}"#))
        #expect(tool.helper == nil && tool.session == "s1")
        #expect(packet(provider, #"{"hook_event_name":"Stop",\#(Self.base),"agent_id":"h1"}"#) == nil)
    }

    @Test func qwensHelpersAreCounted() {
        #expect(packet(.qwen, #"{"hook_event_name":"SubagentStart",\#(Self.base),"agent_id":"h1"}"#)?.helper == "h1")
        #expect(packet(.qwen, #"{"hook_event_name":"SubagentStop",\#(Self.base),"agent_id":"h1"}"#)?.helper == "h1")
    }

    @Test(arguments: [
        (AgentProvider.qwen, "/opt/homebrew/bin/node"), (.qoder, "/Users/me/.local/bin/qoder"), (.droid, "/Users/me/.local/bin/droid"),
        (.gemini, "/opt/homebrew/bin/node"), (.copilot, "/opt/homebrew/bin/copilot"), (.kiro, "/Users/me/.local/bin/kiro-cli"),
        (.kimi, "/Users/me/.local/bin/kimi"),
    ])
    func theProgramIsRecognised(_ provider: AgentProvider, _ path: String) {
        var origin = AgentOrigin()
        origin.inspect(30, path: "/bin/sh", provider: provider) { _ in nil }
        origin.inspect(20, path: path, provider: provider) { _ in nil }
        origin.inspect(10, path: "/Terminal.app/Contents/MacOS/Terminal", provider: provider) { _ in "com.apple.Terminal" }
        #expect(origin.owner == 20 && origin.application == "com.apple.Terminal")
    }
}

/// Cursor, called Grok Build in its newest versions. It says when a turn runs
/// and ends, never that it waits for somebody.
struct CursorPacketTests {
    private let base = #""conversation_id":"c1","generation_id":"g1","cursor_version":"3.36.4","workspace_roots":["/Users/me/acme"],"user_email":"private@example.com""#

    private func packet(_ event: String, _ fields: String = "", _ provider: AgentProvider = .cursor) -> AgentPacket? {
        AgentPacket.extract(Data(#"{"hook_event_name":"\#(event)",\#(fields.isEmpty ? "" : fields + ",")\#(base)}"#.utf8),
                            provider: provider, origin: AgentOrigin())
    }

    @Test func aPromptNamesTheTaskAndTheTurn() throws {
        let row = try #require(packet("beforeSubmitPrompt", #""prompt":"Fix the failing test\nprivate","attachments":[{"file_path":"/private"}]"#))
        #expect(row.event == "UserPromptSubmit" && row.session == "c1" && row.turn == "g1")
        #expect(row.title == "Fix the failing test" && row.project == "acme")
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
    }

    @Test(arguments: [("completed", "Stop"), ("aborted", "Interrupt"), ("error", "StopFailure")])
    func theEndSaysHowItEnded(_ status: String, _ event: String) {
        #expect(packet("stop", #""status":"\#(status)""#)?.event == event)
    }

    @Test func toolsShowThatItWorks() {
        #expect(packet("postToolUse", #""tool_name":"Shell","tool_use_id":"t1""#)?.tool == "Bash")
        #expect(packet("sessionEnd", #""session_id":"c1""#)?.event == "SessionEnd")
    }

    /// An answer it doesn't understand to one of these would block the agent.
    @Test func noHookThatDecidesAnything() {
        let names = AgentProvider.cursor.info.hooks.map(\.name)
        #expect(Set(names) == ["beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "stop", "sessionEnd"])
        #expect(AgentPacket.events(for: .cursor).isDisjoint(with: ["PermissionRequest", "Notification", "PreToolUse"]))
    }

    /// Cursor also runs the hooks in Claude's settings. Its work isn't Claude's.
    @Test func itsWorkIsNeverCalledClaudes() {
        for event in ["UserPromptSubmit", "Stop", "PostToolUse"] { #expect(packet(event, #""session_id":"c1""#, .claude) == nil) }
    }
}
