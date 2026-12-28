import Darwin
import Foundation
import Testing
import os
@testable import ArriveIPC

struct AgentWireTests {
    private func packet(_ fields: [String: Any], provider: AgentProvider = .claude) throws -> AgentPacket? {
        let defaults = ["session_id": "s-1", "hook_event_name": "UserPromptSubmit"] as [String: Any]
        let data = try JSONSerialization.data(withJSONObject: defaults.merging(fields) { _, new in new })
        return AgentPacket.extract(data, provider: provider, origin: AgentOrigin())
    }

    @Test func carriesOnlySafeDisplayMetadata() throws {
        let safe = try #require(try packet([
            "cwd": "/project/workspace/acme/", "prompt": "Fix the report\nomitted",
            "owner": 45, "applicationPID": 91, "application": "com.apple.Terminal", "tty": "/dev/ttys001",
            "transcript_path": "omitted", "tool_input": ["command": "omitted"],
            "tool_response": "omitted", "last_assistant_message": "omitted"
        ]))
        #expect(safe.project == "acme")
        #expect(safe.title == "Fix the report")
        #expect(safe.owner == 0 && safe.applicationPID == nil && safe.application == nil && safe.tty == nil)
        let frame = try JSONEncoder().encode(safe)
        #expect(!String(decoding: frame, as: UTF8.self).contains("omitted"))
        let long = String(repeating: "testing ", count: 12)
        let clipped = try #require(try packet(["prompt": long]))
        #expect(clipped.title?.count == 60)
        #expect(try packet(["session_title": "Title", "prompt": "Fallback"])?.title == "Title")
    }

    @Test func hidesFolderNamesTheAppsMadeUp() throws {
        let id = "5e1f0a2b-3c4d-4e5f-8a6b-7c8d9e0f1a2b"
        for (path, project) in [
            // Claude's Mac app and its worktrees.
            ("/Users/me/Library/Application Support/Claude/scratch-workspaces/\(id)/scratch-2026-12-25-800002", nil),
            ("/Users/me/Code/acme/.claude/worktrees/brave-otter-3f21", "acme"),
            ("/Users/me/Code/acme/.claude/worktrees/brave-otter-3f21/web", "web"),
            // Codex dates each chat, then shortens its first prompt.
            ("/Users/me/Documents/Codex/2026-12-25/write-a-short-packing-list", nil),
            ("/Users/me/Documents/Codex/2026-12-25", nil),
            ("/Users/me/Documents/Codex/2026-12-25/new-chat/site", "site"),
            ("/Users/me/.codex/worktrees/acme-sample-app-0a1b2c3d/acme", "acme"),
            ("/private/tmp/\(id)", nil), ("/private/tmp/local_\(id)", nil), ("/private/tmp/0a1b2c3d", nil),
            // Folders people name themselves.
            ("/Users/me/Documents/Codex", "Codex"), ("/Users/me/scratch", "scratch"),
            ("/Users/me/Trips/2026-12-25/photos", "photos"), ("/Users/me/2048", "2048"),
            ("/Users/me/facade", "facade"), ("/Users/me/invoices-20261225", "invoices-20261225")
        ] as [(String, String?)] {
            let row = try #require(try packet(["cwd": path]))
            #expect(row.project == project, "\(path)")
        }
    }

    @Test func everydayWordsDoNotDisqualifySafeTitles() throws {
        for title in ["Make it better", "Go over this", "Cat photos please", "Node support needed",
                      "Echo this back", "Swift app onboarding"] {
            #expect(try packet(["prompt": title])?.title == title)
        }
        for title in ["cat /private/test", "swift --version", "echo $HOME", "node script > log"] {
            #expect(try packet(["prompt": title])?.title == nil)
        }
    }

    @Test func rejectsMalformedAndUnsafeFields() throws {
        for value in ["a/b", "a\\b", "a|b", "a\u{202e}b", "a\u{1b}b", "a=b", "git status", "Bearer value"] {
            let row = try #require(try packet(["prompt": value]))
            #expect(row.title == nil)
        }
        #expect(try packet(["session_id": "../bad"]) == nil)
        #expect(try packet(["agent_id": "../bad"]) == nil)
        #expect(try packet(["hook_event_name": "unknown"]) == nil)
        #expect(try packet(["hook_event_name": "Notification"], provider: .codex) == nil)
        #expect(try packet(["tool_name": "unknown"])?.tool == nil)
        #expect(AgentPacket.extract(Data([255]), provider: .codex, origin: AgentOrigin()) == nil)
    }

    @Test func preservesQuestionPairHelpersAndTaskIDs() throws {
        for event in ["PreToolUse", "PostToolUse"] {
            let question = try #require(try packet([
                "hook_event_name": event, "tool_name": "request_user_input",
                "tool_use_id": "call_1", "turn_id": "turn-1"
            ], provider: .codex))
            #expect(question.event == event && question.tool == "request_user_input")
            #expect(question.request == "call_1" && question.turn == "turn-1")
        }
        let helper = try #require(try packet(["agent_id": "worker-1", "prompt": "Helper"], provider: .codex))
        #expect(helper.helper == "worker-1" && helper.title == nil)
        let task = try #require(try packet(["hook_event_name": "PostToolUse", "tool_name": "TaskUpdate",
                                        "tool_input": ["taskId": "1", "status": "completed"]]))
        #expect(task.task == "1" && task.completed == true)
        let signIn = try #require(try packet(["hook_event_name": "Notification", "notification_type": "elicitation_url_dialog"]))
        #expect(signIn.reason == "elicitation_url_dialog")
    }

    @Test func usesNativeOwnerAndOuterApplication() {
        var origin = AgentOrigin()
        origin.inspect(20, path: "/bin/zsh", provider: .codex) { _ in nil }
        origin.inspect(19, path: "/ChatGPT.app/Contents/Resources/CodexCLI.app/Contents/MacOS/codex", provider: .codex)
        origin.inspect(18, path: "/bin/node", provider: .codex) { _ in nil }
        origin.inspect(17, path: "/Terminal.app/Contents/MacOS/Terminal", provider: .codex) { _ in "com.apple.Terminal" }
        #expect(origin.applicationPID == 17)
        #expect(origin.owner == 19 && origin.application == "com.apple.Terminal")
        var native = AgentOrigin()
        native.inspect(10, path: "/local/share/claude/versions/1.2.3", provider: .claude)
        native.inspect(9, path: "/Claude.app/Contents/Helpers/agent-bridge", provider: .claude) { _ in nil }
        native.inspect(8, path: "/Claude.app/Contents/MacOS/Claude", provider: .claude) { _ in
            "com.anthropic.claudefordesktop"
        }
        #expect(native.applicationPID == 8)
        #expect(native.owner == 10 && native.application == "com.anthropic.claudefordesktop")
        var nested = AgentOrigin()
        nested.inspect(12, path: "/bin/codex", provider: .codex)
        nested.inspect(11, path: "/bin/python3", provider: .codex) { _ in nil }
        nested.inspect(10, path: "/ChatGPT.app/Contents/MacOS/ChatGPT", provider: .codex) { _ in "com.openai.codex" }
        #expect(nested.applicationPID == 10)
        #expect(nested.application == nil)
        var otherApp = AgentOrigin()
        otherApp.inspect(10, path: "/bin/claude", provider: .claude)
        otherApp.inspect(9, path: "/ChatGPT.app/Contents/MacOS/ChatGPT", provider: .claude) { _ in "com.openai.codex" }
        #expect(otherApp.applicationPID == 9)
        #expect(otherApp.application == nil)
        #expect(AgentOrigin.isTTY("/dev/ttys008"))
        #expect(!AgentOrigin.isTTY("/dev/ttys008\n"))
        #expect(!AgentOrigin.isTTY("/dev/ttys00x"))
    }

    @Test func nearestRegularHostUsesOnlyItsPIDAndIgnoresSenderClaims() throws {
        let data = Data(#"{"hook_event_name":"Stop","session_id":"fake","applicationPID":6}"#.utf8)
        for host in ["com.microsoft.VSCode", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", ""] {
            var origin = AgentOrigin()
            origin.inspect(95, path: "/local/claude", provider: .claude)
            origin.inspect(94, path: "/bin/zsh", provider: .claude) { _ in nil }
            origin.inspect(93, path: "/host.app/Contents/Frameworks/helper", provider: .claude) { _ in nil }
            origin.inspect(92, path: "/host.app/Contents/MacOS/host", provider: .claude) { _ in host }
            origin.inspect(91, path: "/Terminal.app/Contents/MacOS/Terminal", provider: .claude) { _ in "com.apple.Terminal" }
            let packet = try #require(AgentPacket.extract(data, provider: .claude, origin: origin))
            #expect(packet.applicationPID == 92 && packet.application == nil)
            let encoded = try JSONEncoder().encode(packet)
            #expect(try JSONDecoder().decode(AgentPacket.self, from: encoded) == packet)
        }
        var embedded = AgentOrigin()
        embedded.inspect(94, path: "/bin/node", provider: .claude) { _ in nil }
        embedded.inspect(93, path: "/host.app/Contents/MacOS/host", provider: .claude) { _ in "com.microsoft.VSCode" }
        #expect(embedded.owner == 0 && embedded.applicationPID == 93 && embedded.application == nil)
        var detached = AgentOrigin()
        detached.inspect(94, path: "/local/claude", provider: .claude)
        detached.inspect(93, path: "/bin/tmux", provider: .claude) { _ in nil }
        detached.tty = "/dev/ttys002"
        let result = try #require(AgentPacket.extract(data, provider: .claude, origin: detached))
        #expect(result.applicationPID == nil && result.application == nil)
        for invalid: Int32 in [-1, 0, 1, 94] {
            detached.applicationPID = invalid
            #expect(AgentPacket.extract(data, provider: .claude, origin: detached) == nil)
        }
    }

    private static let made = "local_00000000-1111-4222-8333-444444444444"
    private static let desktop = "com.anthropic.claudefordesktop"

    /// The hook's ancestors, nearest first, as Claude's app starts them.
    private func origin(_ parents: [String], app: String = desktop, tty: String? = nil, id: String? = made,
                        provider: AgentProvider = .claude) -> AgentOrigin {
        var origin = AgentOrigin()
        for (step, path) in parents.enumerated() {
            origin.inspect(Int32(90 - step), path: path, provider: provider) { _ in step == parents.count - 1 ? app : nil }
        }
        origin.tty = tty
        origin.readConversation(from: id.map { ["CLAUDE_CODE_HOST_SESSION_ID": $0] } ?? [:], provider: provider)
        return origin
    }

    @Test func onlyClaudesOwnAppNamesAConversation() throws {
        let cli = "/Support/Claude/claude.app/Contents/MacOS/claude", helper = "/Applications/Claude.app/Contents/Helpers/disclaimer"
        let app = "/Applications/Claude.app/Contents/MacOS/Claude"
        let data = Data(#"{"hook_event_name":"Stop","session_id":"fake","conversation":"local_00000000-9999-4222-8333-444444444444"}"#.utf8)
        let direct = origin(["/bin/sh", cli, helper, app])
        #expect(direct.application == Self.desktop && direct.conversation == Self.made)
        let packet = try #require(AgentPacket.extract(data, provider: .claude, origin: direct))
        #expect(packet.conversation == Self.made && packet.session == "fake")
        #expect(try JSONDecoder().decode(AgentPacket.self, from: JSONEncoder().encode(packet)) == packet)
        // Each of these inherited the variable from Claude's app.
        for other in [origin(["/bin/sh", "/local/bin/claude", "/bin/zsh", helper, app]),
                      origin(["/bin/sh", "/local/bin/claude", cli, helper, app]),
                      origin(["/bin/sh", cli, helper, app], tty: "/dev/ttys001"),
                      origin(["/bin/sh", "/local/bin/claude", "/bin/zsh", "/Terminal.app/Contents/MacOS/Terminal"], app: "com.apple.Terminal"),
                      origin(["/bin/sh", "/local/bin/claude", "/bin/zsh", "/Code.app/Contents/MacOS/Code"], app: "com.microsoft.VSCode"),
                      origin(["/bin/sh", "/bin/codex", "/ChatGPT.app/Contents/MacOS/ChatGPT"], app: "com.openai.codex", provider: .codex)] {
            #expect(other.conversation == nil)
        }
    }

    @Test func aBadConversationIsLeftOutAndTheEventStillCounts() throws {
        let data = Data(#"{"hook_event_name":"Stop","session_id":"fake"}"#.utf8)
        let uuid = "00000000-1111-4222-8333-44444444abcd"
        for bad in [nil, "", "last", uuid, "local_", "local_" + uuid + "\n", "local_" + uuid + "/x", "local_" + uuid + "?a=b", "local_../new",
                    "local_" + uuid.uppercased(), "LOCAL_" + uuid, "local_cli_" + uuid, "session_" + uuid, " local_" + uuid] {
            let origin = origin(["/bin/sh", "/bin/claude", "/Applications/Claude.app/Contents/MacOS/Claude"], id: bad)
            let packet = try #require(AgentPacket.extract(data, provider: .claude, origin: origin), "\(bad ?? "none")")
            #expect(packet.conversation == nil && packet.application == Self.desktop, "\(bad ?? "none")")
        }
        #expect(AgentPacket.isConversation("local_" + uuid))
        // A sender cannot pair one with another app or provider.
        for (provider, application) in [(AgentProvider.claude, "com.apple.Terminal"), (.claude, nil), (.codex, "com.openai.codex")] as [(AgentProvider, String?)] {
            #expect(!AgentPacket(provider: provider, session: "s", event: "Stop", application: application, conversation: Self.made).valid)
        }
        #expect(!AgentPacket(provider: .claude, session: "s", event: "Stop", application: Self.desktop, conversation: "local_x").valid)
    }

    @Test func acceptAfterHookExitStillDeliversTheFrame() throws {
        let root = URL(fileURLWithPath: "/private/tmp/arrive-agent-" + UUID().uuidString)
        let paths = try HubPaths(directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let delivered = DispatchSemaphore(value: 0)
        let server = AgentServer(paths: paths) { event in
            if event.session == "first" {
                entered.signal()
                _ = resume.wait(timeout: .now() + 2)
            } else if event.session == "second" {
                delivered.signal()
            }
        }
        try server.start()
        defer { resume.signal(); server.stop() }
        func sendAndExit(_ session: String) throws {
            let packet = AgentPacket(provider: .codex, session: session, event: "UserPromptSubmit")
            let data = try AgentWire.encode(packet, token: paths.agentToken())
            let fd = try LocalSocket.connect(to: paths, at: paths.agentSocketPath, before: LocalSocket.now + 1)
            defer { Darwin.close(fd) }
            try LocalSocket.sendFrame(fd, data, before: LocalSocket.now + 1)
        }
        try sendAndExit("first")
        try #require(entered.wait(timeout: .now() + 1) == .success)
        // Hold the serial receiver until the next sender has already closed.
        try sendAndExit("second")
        resume.signal()
        #expect(delivered.wait(timeout: .now() + 1) == .success)
    }

    @Test func privateOneWayTransportRejectsStaleAndWrongKeys() throws {
        let root = URL(fileURLWithPath: "/private/tmp/arrive-agent-" + UUID().uuidString)
        let paths = try HubPaths(directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let received = OSAllocatedUnfairLock(initialState: [String]())
        let server = AgentServer(paths: paths) { event in received.withLock { $0.append(event.session) } }
        #expect(throws: HubError.self) { try paths.agentToken() }
        try server.start()
        defer { server.stop() }
        let old = try paths.agentToken()
        #expect(throws: HubError.self) { try paths.mediaToken() }
        #expect(throws: HubError.self) { try AgentServer(paths: paths) { _ in }.start() }
        #expect(try paths.agentToken() == old)
        server.stop()
        #expect(try paths.socketIdentity(at: paths.agentSocketPath) == nil)
        try server.start()
        let current = try paths.agentToken()
        #expect(old != current)

        func connect() throws -> Int32 {
            try LocalSocket.connect(to: paths, at: paths.agentSocketPath, before: LocalSocket.now + 1)
        }
        let idle = try connect()
        defer { Darwin.close(idle) }
        for (session, token, delay) in [("bad", old, 0), ("late", current, -60), ("good", current, 0)] {
            let packet = AgentPacket(provider: .codex, session: session, event: "Stop", at: .now + Double(delay))
            let fd = try connect()
            defer { Darwin.close(fd) }
            try LocalSocket.sendFrame(fd, AgentWire.encode(packet, token: token), before: LocalSocket.now + 1)
            try LocalSocket.wait(fd, for: POLLIN, before: LocalSocket.now + 1)
            var reply: UInt8 = 0
            #expect(recv(fd, &reply, 1, 0) == 0)
        }
        #expect(received.withLock { $0 } == ["good"])
    }
}
