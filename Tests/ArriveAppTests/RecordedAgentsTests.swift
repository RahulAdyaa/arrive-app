import Foundation
import Testing
@testable import Arrive
@testable import ArriveIPC

/// What four real command-line agents sent on 27 December 2026 (Qwen Code,
/// Gemini CLI, Copilot 1.0.129, Kimi Code 2.9.1), on Linux with a made-up
/// model: a prompt, a command, an approval, and the end. Then the same with
/// Escape at the approval. The order and the fields are theirs. Only
/// Copilot's notification is copied word for word.
@MainActor struct RecordedAgentsTests {
    private final class Clock {
        var offset: TimeInterval = 0
        /// The agent's app is in front, and somebody uses the Mac.
        var inFront = false, inUse = false
        var knowsApp = true
    }
    private let clock = Clock()
    private let tracker: AgentTracker

    init() {
        let clock = clock
        tracker = AgentTracker(automatic: false, now: { .now + clock.offset }, birth: { _ in 1 },
                               children: { _ in [] }, list: { _, reply in reply(nil) })
        tracker.isInFront = { _ in clock.inFront }
        tracker.lastInput = { clock.inUse ? .now + clock.offset : .distantPast }
    }

    private var row: AgentRow? { tracker.rows.first }

    private func send(_ provider: AgentProvider, _ event: String, _ fields: String = "") throws {
        let base: String
        switch provider {
        case .kimi: base = #""session_id":"session_0b5f3f0e-6a43-4d53-9a0c-2f1f0d3f7a11","session_title":"make a file","turn_id":0"#
        case .qwen: base = #""session_id":"q1","prompt_id":"0b5f3f0e-6a43-4d53-9a0c-2f1f0d3f7a11########0""#
        default: base = #""session_id":"52955616-70dc-4368-868f-a35faf1a1f6d""#
        }
        try receive(provider, #"{"hook_event_name":"\#(event)","cwd":"/tmp/work/demo-app",\#(base)\#(fields.isEmpty ? "" : ",")\#(fields)}"#)
    }

    private func receive(_ provider: AgentProvider, _ json: String) throws {
        var origin = AgentOrigin()
        origin.owner = 9
        if clock.knowsApp { origin.applicationPID = 77 }
        let packet = try #require(AgentPacket.extract(Data(json.utf8), provider: provider, origin: origin))
        tracker.receive(AgentPacket(
            provider: provider, session: packet.session, event: packet.event, at: .now + clock.offset, owner: packet.owner,
            project: packet.project, title: packet.title, tool: packet.tool, helper: packet.helper, request: packet.request,
            reason: packet.reason, turn: packet.turn, applicationPID: packet.applicationPID))
        clock.offset += 0.4
        tracker.tick()
        clock.offset -= 0.4
    }

    private func later(_ seconds: TimeInterval) { clock.offset += seconds; tracker.tick() }

    private func upToTheApproval(_ provider: AgentProvider) throws {
        switch provider {
        case .qwen:
            try send(.qwen, "SessionStart")
            try send(.qwen, "UserPromptSubmit", #""prompt":"make a file""#)
            try send(.qwen, "PreToolUse", #""tool_name":"run_shell_command","tool_use_id":"t1""#)
            try send(.qwen, "PermissionRequest", #""tool_name":"run_shell_command""#)
            // The request already said it.
            #expect(AgentPacket.extract(Data(#"{"hook_event_name":"Notification","session_id":"q1","notification_type":"permission_prompt","title":"Permission needed"}"#.utf8),
                                        provider: .qwen, origin: AgentOrigin()) == nil)
            #expect(row?.detail == "Wants to run a command")
        case .gemini:
            try send(.gemini, "SessionStart")
            try send(.gemini, "BeforeAgent", #""prompt":"make a file""#)
            try send(.gemini, "BeforeTool", #""tool_name":"run_shell_command""#)
            try send(.gemini, "Notification", #""notification_type":"ToolPermission""#)
            #expect(row?.detail == "Needs approval")
        case .copilot:
            try send(.copilot, "SessionStart", #""initial_prompt":"make a file""#)
            try send(.copilot, "UserPromptSubmit", #""prompt":"make a file""#)
            try receive(.copilot, #"{"sessionId":"52955616-70dc-4368-868f-a35faf1a1f6d","timestamp":1798396590355,"cwd":"/tmp/work/demo-app","message":"Run command: touch made.txt","title":"Permission needed","hook_event_name":"Notification","notification_type":"permission_prompt"}"#)
            #expect(row?.detail == "Needs approval")
        default:
            try send(.kimi, "UserPromptSubmit", #""prompt":[{"type":"text","text":"make a file"}]"#)
            try send(.kimi, "PreToolUse", #""tool_name":"Bash","tool_call_id":"c1""#)
            try send(.kimi, "PermissionRequest", #""tool_name":"Bash","tool_call_id":"c1","agent_id":"main""#)
            #expect(row?.detail == "Wants to run a command")
        }
        #expect(tracker.rows.count == 1 && row?.state == .waiting && row?.name == "make a file" && row?.project == "demo-app")
    }

    @Test(arguments: [AgentProvider.qwen, .gemini, .copilot, .kimi])
    func allowedAndDone(_ provider: AgentProvider) throws {
        try upToTheApproval(provider)
        switch provider {
        case .qwen:
            try send(.qwen, "PostToolUse", #""tool_name":"run_shell_command","tool_use_id":"t1""#)
            #expect(row?.state == .working)
            try send(.qwen, "Stop")
            #expect(row?.state == .finished)
            try send(.qwen, "Notification", #""notification_type":"idle_prompt","title":"Waiting for input""#)
        case .gemini:
            try send(.gemini, "AfterTool", #""tool_name":"run_shell_command""#)
            #expect(row?.state == .working)
            try send(.gemini, "AfterAgent")
        case .copilot:
            try send(.copilot, "PostToolUse", #""tool_name":"Bash","tool_use_id":"t1""#)
            #expect(row?.state == .working)
            try send(.copilot, "Stop", #""stop_reason":"end_turn""#)
        default:
            try send(.kimi, "PermissionResult", #""tool_name":"Bash","tool_call_id":"c1","agent_id":"main""#)
            #expect(row?.state == .working && row?.detail == "Running a command")
            try send(.kimi, "PostToolUse", #""tool_name":"Bash","tool_call_id":"c1""#)
            #expect(row?.detail == "Working")
            try send(.kimi, "Stop")
        }
        #expect(tracker.rows.count == 1 && row?.state == .finished && row?.name == "make a file")
    }

    @Test func qwenAndKimiSayWhenSomebodyPressedEscape() throws {
        try upToTheApproval(.qwen)
        // No Stop, only this.
        try send(.qwen, "Notification", #""notification_type":"idle_prompt","title":"Waiting for input""#)
        #expect(row?.state == .stopped && row?.name == "make a file")
        tracker.disconnect(.qwen)
        try upToTheApproval(.kimi)
        try send(.kimi, "PermissionResult", #""tool_name":"Bash","tool_call_id":"c1","agent_id":"main""#)
        try send(.kimi, "PostToolUseFailure", #""tool_name":"Bash","tool_call_id":"c1""#)
        try send(.kimi, "Stop")
        #expect(row?.isActive == false)
    }

    // Nothing at all is sent after Escape. It can only be pressed in the
    // agent's own app, so somebody who never went there still has to answer.

    private static let silent: [AgentProvider] = [.gemini, .copilot]

    /// Somebody goes to the agent's app for a moment.
    private func visit() {
        clock.inFront = true
        clock.inUse = true
        later(1)
        clock.inFront = false
        later(1)
    }

    @Test(arguments: silent) func aRequestNobodyWentToKeepsItsMark(_ provider: AgentProvider) throws {
        var alerts = 0
        tracker.onAttention = { _, _ in alerts += 1 }
        try upToTheApproval(provider)
        // Busy in another app.
        clock.inUse = true
        later(100)
        #expect(row?.state == .waiting && row?.detail == "Needs approval" && row?.saysWhen == false)
        later(330)
        #expect(row?.state == .waiting && row?.detail == "Asked for approval 7 min ago" && row?.saysWhen == true)
        // Nor does it end after an hour.
        later(7_200)
        #expect(row?.state == .waiting && row?.detail == "Asked for approval 127 min ago" && alerts == 3, "Two reminders, one for each late look")
        visit()
        later(100)
        #expect(row?.state == .waiting)
        later(30)
        #expect(row?.state == .quiet && row?.detail == "Asked for approval 129 min ago" && alerts == 3)
        later(3_600)
        #expect(row?.state == .stopped)
    }

    @Test(arguments: silent) func twoMinutesAfterAVisitTheMarkGoes(_ provider: AgentProvider) throws {
        try upToTheApproval(provider)
        later(60)
        visit()
        later(110)
        #expect(row?.state == .waiting && row?.detail == "Asked for approval 2 min ago")
        later(15)
        #expect(row?.state == .quiet && row?.detail == "Asked for approval 3 min ago")
        // It was still waiting after all.
        let tool = provider == .gemini ? ("AfterTool", "run_shell_command") : ("PostToolUse", "Bash")
        try send(provider, tool.0, #""tool_name":"\#(tool.1)""#)
        #expect(row?.state == .working)
    }

    /// Between two looks, once a second.
    @Test func aVeryShortVisitCounts() throws {
        try upToTheApproval(.gemini)
        later(60)
        clock.inUse = true
        tracker.hostLeftForeground { _ in true }
        later(125)
        #expect(row?.state == .quiet)
    }

    @Test(arguments: silent) func withoutAKnownAppTheMarkGoesAfterFifteenMinutes(_ provider: AgentProvider) throws {
        clock.knowsApp = false
        try upToTheApproval(provider)
        later(880)
        #expect(row?.state == .waiting && row?.detail == "Asked for approval 14 min ago")
        later(30)
        #expect(row?.state == .quiet && row?.detail == "Asked for approval 15 min ago")
    }

    @Test func anAppAlreadyInFrontCountsOnlyIfItStaysOrComesBack() throws {
        clock.inFront = true
        clock.inUse = true
        try upToTheApproval(.gemini)
        // On the way to another app when the request came.
        later(1)
        tracker.hostLeftForeground { _ in true }
        clock.inFront = false
        later(600)
        #expect(row?.state == .waiting)
        clock.inFront = true
        later(1)
        later(125)
        #expect(row?.state == .quiet)

        tracker.disconnect(.gemini)
        clock.offset = 0
        try upToTheApproval(.gemini)
        for _ in 0..<5 { later(1) }
        later(125)
        #expect(row?.state == .quiet)
    }

    /// The agent's app stays in front while nobody is at the Mac.
    @Test func walkingAwayIsNotAVisit() throws {
        clock.inFront = true
        try upToTheApproval(.copilot)
        for _ in 0..<5 { later(1) }
        later(600)
        #expect(row?.state == .waiting && row?.detail == "Asked for approval 10 min ago")
        // Back again.
        clock.inUse = true
        later(1)
        later(125)
        #expect(row?.state == .quiet)
    }

    /// Two commands at once: the visit was for the first one.
    @Test func aSecondRequestNeedsAVisitOfItsOwn() throws {
        var alerts = 0
        tracker.onAttention = { _, _ in alerts += 1 }
        try upToTheApproval(.gemini)
        visit()
        later(60)
        clock.inUse = false
        try send(.gemini, "Notification", #""notification_type":"ToolPermission""#)
        later(400)
        #expect(row?.state == .waiting && row?.detail == "Asked for approval 6 min ago" && alerts == 1)
        // One that comes after the mark is gone calls again.
        visit()
        later(125)
        #expect(row?.state == .quiet)
        try send(.gemini, "Notification", #""notification_type":"ToolPermission""#)
        #expect(row?.state == .waiting && row?.detail == "Needs approval")
        later(1)
        #expect(alerts == 2)
    }

    @Test(arguments: [AgentProvider.gemini, .copilot])
    func theNextPromptOrTheEndClearsIt(_ provider: AgentProvider) throws {
        try upToTheApproval(provider)
        try send(provider, provider == .gemini ? "BeforeAgent" : "UserPromptSubmit", #""prompt":"now the docs please""#)
        #expect(tracker.rows.count == 1 && row?.state == .working && row?.name == "now the docs please")
        try send(provider, "SessionEnd", #""reason":"user_exit""#)
        #expect(row?.state == .stopped)
        // And after an hour without a word it is over.
        tracker.disconnect(provider)
        try send(provider, provider == .gemini ? "BeforeAgent" : "UserPromptSubmit", #""prompt":"make a file""#)
        later(3_700)
        #expect(row?.state == .stopped)
    }

    @Test func kimisPromptIsAListOfParts() throws {
        let json = #"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":[{"type":"image"},{"type":"text","text":"make a file\nprivate"}]}"#
        let packet = try #require(AgentPacket.extract(Data(json.utf8), provider: .kimi, origin: AgentOrigin()))
        #expect(packet.title == "make a file")
    }
}
