import Darwin
import Foundation
import Testing
import os
@testable import ArriveIPC

/// The one place where Arrive writes back to an agent. Every way a request
/// can go wrong has to end in "no answer", never in Allow.
@Suite(.serialized) final class AgentAskTests {
    private let directory = URL(fileURLWithPath: "/private/tmp/" + String(UUID().uuidString.prefix(8)))
    private let paths: HubPaths
    private var server: AgentServer!
    private let asked = OSAllocatedUnfairLock(initialState: [AgentAsk]())
    private let events = OSAllocatedUnfairLock(initialState: [String]())
    private let ended = OSAllocatedUnfairLock(initialState: [UUID]())

    init() throws {
        paths = try HubPaths(directory: directory)
        server = AgentServer(paths: paths, onAsk: { [asked] ask in asked.withLock { $0.append(ask) } },
                             onAskEnded: { [ended] id in ended.withLock { $0.append(id) } }) { [events] event in
            events.withLock { $0.append(event.session) }
        }
        try server.start()
    }

    deinit {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func hook(_ fields: [String: Any] = [:]) throws -> Data {
        let base: [String: Any] = ["session_id": "s-1", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
                                   "tool_input": ["command": "npm install", "description": "Install"]]
        return try JSONSerialization.data(withJSONObject: base.merging(fields) { _, new in new })
    }

    private func ask(_ command: String = "npm install") throws -> AgentAsk {
        try #require(AgentAsk.extract(hook(["tool_input": ["command": command]]), provider: .claude))
    }

    /// Runs the hook's side on its own thread, as a separate process would.
    private func wait(_ ask: AgentAsk, seconds: Double = 5,
                      alive: @escaping @Sendable () -> Bool = { true }) throws -> Task<Bool?, Never> {
        let (paths, token) = (paths, try paths.agentToken())
        // A real thread each. Tasks share a few, so on a small Mac nine waits would come one after another.
        return Task.detached {
            await withCheckedContinuation { done in
                Thread.detachNewThread {
                    done.resume(returning: AgentHook.answer(to: ask, paths: paths, token: token,
                                                            before: LocalSocket.now + seconds, alive: alive))
                }
            }
        }
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    private var count: Int { asked.withLock { $0.count } }

    @Test func showsTheWholeRequestWithTheMainPartFirst() throws {
        let command = "echo one\n\u{202e}two && rm -rf build"
        let ask = try #require(AgentAsk.extract(hook(["tool_input": [
            "run_in_background": true, "command": command, "description": "Say one", "timeout": 5000
        ]]), provider: .claude))
        #expect(ask.session == "s-1" && ask.tool == "Bash")
        #expect(ask.fields.map(\.name) == ["command", "description", "run_in_background", "timeout"])
        // Untouched here. The card marks what can't be seen.
        #expect(ask.fields.map(\.value) == [command, "Say one", "true", "5000"])

        let placed = try #require(AgentAsk.extract(hook(["cwd": NSHomeDirectory() + "/acme", "tool_input": ["command": "rm -rf build"]]),
                                                   provider: .claude))
        #expect(placed.fields == [.init(name: "command", value: "rm -rf build"), .init(name: "in folder", value: "~/acme")])

        let edit = try #require(AgentAsk.extract(hook(["tool_name": "mcp__files__edit", "tool_input": [
            "edits": [["new": "b", "old": "a/c"]], "file_path": "/tmp/a"
        ]]), provider: .claude))
        #expect(edit.tool == "mcp__files__edit")
        #expect(edit.fields.map(\.value) == ["/tmp/a", #"[{"new":"b","old":"a/c"}]"#])
    }

    @Test func leavesEverythingElseToTheAgent() throws {
        for fields in [["hook_event_name": "PreToolUse"], ["session_id": "../bad"], ["agent_id": "../bad"],
                       // Claude shows a helper's question only once the hook has ended.
                       ["agent_id": "h1"],
                       ["tool_name": ""], ["tool_name": 4], ["tool_input": "text"], ["tool_input": NSNull()],
                       // Allow is no answer to a question or a plan.
                       ["tool_name": "AskUserQuestion"], ["tool_name": "ExitPlanMode"],
                       // Too long to show in full.
                       ["tool_input": ["command": String(repeating: "a", count: 70_000)]]] as [[String: Any]] {
            #expect(try AgentAsk.extract(hook(fields), provider: .claude) == nil)
        }
        for provider in AgentProvider.allCases where provider != .claude {
            #expect(try AgentAsk.extract(hook(), provider: provider) == nil)
        }
        #expect(AgentAsk.extract(Data("bad".utf8), provider: .claude) == nil)
    }

    @Test(arguments: [true, false]) func oneClickAnswersOneRequest(allow: Bool) async throws {
        let ask = try ask()
        let reply = try wait(ask)
        try await until { count == 1 }
        #expect(asked.withLock { $0.first?.fields } == ask.fields)
        // Longer than an ordinary event may stay connected.
        try await Task.sleep(for: .milliseconds(350))
        #expect(ended.withLock { $0.isEmpty })
        #expect(server.answer(ask.id, allow: allow))
        #expect(await reply.value == allow)
        #expect(!server.answer(ask.id, allow: true), "a double click has nothing left to answer")
    }

    @Test func twoRequestsNeverSwapAnswers() async throws {
        let first = try ask("one"), second = try ask("two")
        let one = try wait(first), two = try wait(second)
        try await until { count == 2 }
        #expect(server.answer(second.id, allow: true))
        #expect(await two.value == true)
        #expect(server.answer(first.id, allow: false))
        #expect(await one.value == false)
    }

    @Test func anAnswerInTheAgentWithdrawsTheRequest() async throws {
        let ask = try ask()
        let gone = OSAllocatedUnfairLock(initialState: false)
        let reply = try wait(ask, alive: { !gone.withLock { $0 } })
        try await until { count == 1 }
        gone.withLock { $0 = true }
        #expect(await reply.value == nil)
        try await until { ended.withLock { $0 == [ask.id] } }
        #expect(!server.answer(ask.id, allow: true), "a late click reaches nobody")
    }

    @Test func timeQuittingAndDismissalAreNotAnswers() async throws {
        let late = try wait(ask(), seconds: 0.3)
        #expect(await late.value == nil)
        let dismissed = try ask()
        let second = try wait(dismissed)
        try await until { count == 2 }
        server.dismiss(dismissed.id)
        #expect(await second.value == nil)
        let third = try wait(ask())
        try await until { count == 3 }
        server.stop()
        #expect(await third.value == nil)
        let closed = try wait(ask())
        #expect(await closed.value == nil, "Arrive is closed")
    }

    @Test func aLongRequestArrivesWhole() async throws {
        let text = String(repeating: "echo \"line\"\n", count: 4_000)
        let long = try ask(text)
        let reply = try wait(long)
        try await until { count == 1 }
        #expect(asked.withLock { $0.first?.fields.first?.value } == text)
        #expect(server.answer(long.id, allow: false))
        #expect(await reply.value == false)
    }

    /// Someone else's bytes on the socket, with or without the right key.
    @Test func onlyTheMatchingAnswerCounts() throws {
        let ask = try ask()
        func reply(_ text: String) -> Bool? { AgentWire.decodeAnswer(Data(text.utf8), to: ask.id) }
        let id = ask.id.uuidString
        #expect(reply(#"{"v":1,"id":"\#(id)","allow":true}"#) == true)
        #expect(reply(#"{"v":1,"id":"\#(id)","allow":false}"#) == false)
        for text in ["", "{}", "true", #"{"v":2,"id":"\#(id)","allow":true}"#, #"{"v":1,"allow":true}"#,
                     #"{"v":1,"id":"\#(UUID().uuidString)","allow":true}"#, #"{"v":1,"id":"\#(id)"}"#,
                     #"{"v":1,"id":"\#(id)","allow":1}"#, #"{"v":1,"id":"\#(id)","allow":"true"}"#] {
            #expect(reply(text) == nil, "\(text)")
        }
    }

    @Test func refusesBadKeysOldRequestsAndCrowds() async throws {
        let ask = try ask()
        let wrong = Task.detached { [paths] in
            AgentHook.answer(to: ask, paths: paths, token: String(repeating: "0", count: 64),
                             before: LocalSocket.now + 1, alive: { true })
        }
        #expect(await wrong.value == nil)
        var old = ask
        old.at = Date(timeIntervalSinceNow: -60)
        let stale = try wait(old, seconds: 1)
        #expect(await stale.value == nil)
        #expect(count == 0)

        let waiting = try (0..<9).map { try wait(self.ask("\($0)"), seconds: 1.5) }
        try await until { count == 8 }
        for reply in waiting { #expect(await reply.value == nil) }
        #expect(count == 8)
    }

    @Test func eventsStillArriveWhileARequestWaits() async throws {
        let ask = try ask()
        let reply = try wait(ask)
        try await until { count == 1 }
        // An ordinary event keeps its small limit and gets nothing back.
        let packet = AgentPacket(provider: .claude, session: "s-2", event: "Stop")
        let frame = try AgentWire.encode(packet, token: paths.agentToken())
        guard case .event = try AgentWire.decode(frame, paths: paths) else { Issue.record("not an event"); return }
        let padded = frame.dropLast() + Data(repeating: 32, count: AgentWire.limit) + Data("}".utf8)
        #expect(throws: HubError.self) { _ = try AgentWire.decode(padded, paths: paths) }
        try AgentWire.send(frame, paths: paths, before: LocalSocket.now + 1)
        try await until { events.withLock { $0 == ["s-2"] } }
        #expect(server.answer(ask.id, allow: true))
        #expect(await reply.value == true)
    }

    @Test func printsOnlyClaudesDecisionFormat() throws {
        let allow = try #require(try JSONSerialization.jsonObject(with: AgentHook.decision(true)) as? [String: [String: Any]])
        #expect(allow["hookSpecificOutput"]?["hookEventName"] as? String == "PermissionRequest")
        #expect(allow["hookSpecificOutput"]?["decision"] as? [String: String] == ["behavior": "allow"])
        let deny = try #require(try JSONSerialization.jsonObject(with: AgentHook.decision(false)) as? [String: [String: Any]])
        let decision = try #require(deny["hookSpecificOutput"]?["decision"] as? [String: String])
        #expect(decision["behavior"] == "deny" && decision["message"]?.isEmpty == false && decision.count == 2)
    }
}
