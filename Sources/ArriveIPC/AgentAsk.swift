import Darwin
import Foundation

/// One permission request, word for word, while its hook waits. It exists
/// only for a person who turned on answering. It is never logged or saved.
public struct AgentAsk: Codable, Equatable, Identifiable, Sendable {
    public struct Field: Codable, Equatable, Sendable {
        public let name, value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }

    /// Fresh for each waiting hook. An answer is good for this and no other.
    public let id: UUID
    public let provider: AgentProvider
    public let session: String
    public let tool: String
    public let fields: [Field]
    var at: Date

    public init(id: UUID = UUID(), provider: AgentProvider, session: String,
                tool: String, fields: [Field], at: Date = .now) {
        self.id = id
        self.provider = provider
        self.session = session
        self.tool = tool
        self.fields = fields
        self.at = at
    }

    var valid: Bool {
        provider.info.takesAnswers && AgentPacket.identifier(session) != nil && (1...128).contains(tool.utf8.count)
    }

    /// Nil means the agent asks alone, as if Arrive weren't there. Nothing
    /// is shortened: what can't be shown in full can't be allowed here.
    static func extract(_ data: Data, provider: AgentProvider) -> AgentAsk? {
        guard let hook = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              hook["hook_event_name"] as? String == "PermissionRequest",
              let session = hook["session_id"] as? String, let tool = hook["tool_name"] as? String,
              // Allow is no answer to a question, and a plan is more than one step.
              tool != "AskUserQuestion", tool != "ExitPlanMode",
              // Claude shows a helper's question only once the hook has ended.
              (hook["agent_id"] ?? NSNull()) is NSNull,
              let input = hook["tool_input"] as? [String: Any] else { return nil }
        let first = ["command", "file_path", "notebook_path", "path", "url", "query", "old_string", "new_string"]
        func rank(_ name: String) -> Int { first.firstIndex(of: name) ?? first.count }
        var fields: [Field] = []
        for name in input.keys.sorted(by: { (rank($0), $0) < (rank($1), $1) }) {
            if let text = input[name] as? String { fields.append(Field(name: name, value: text)); continue }
            guard let value = input[name], let json = try? JSONSerialization.data(withJSONObject: value,
                options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
            fields.append(Field(name: name, value: String(decoding: json, as: UTF8.self)))
        }
        // The same command does something else in another folder.
        if let folder = hook["cwd"] as? String {
            let home = NSHomeDirectory()
            fields.append(Field(name: "in folder", value: folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder))
        }
        let ask = AgentAsk(provider: provider, session: session, tool: tool, fields: fields)
        guard ask.valid, let size = try? AgentWire.encode(ask, token: String(repeating: "0", count: 64)).count,
              size <= AgentWire.askLimit else { return nil }
        return ask
    }
}

extension AgentHook {
    /// As long as somebody might still walk back to the Mac. The agent's own
    /// prompt works the whole time.
    public static let answerLimit = 600

    /// Returns what to print, or nil to print nothing and let the agent's own
    /// prompt decide. Only a click in Arrive can produce anything else.
    public static func ask(_ provider: AgentProvider) -> Data? {
        let parent = getppid()
        let data = input(before: LocalSocket.now + 2)
        // Nobody sits in front of "claude -p" or a script. There the hook
        // would hold up a request that is refused at once without it.
        let entry = ProcessInfo.processInfo.environment["CLAUDE_CODE_ENTRYPOINT"] ?? ""
        guard let data, !entry.hasPrefix("sdk"), let (paths, token) = (try? receiver()) ?? nil,
              let ask = AgentAsk.extract(data, provider: provider),
              let allow = answer(to: ask, paths: paths, token: token,
                                 before: LocalSocket.now + Double(answerLimit),
                                 alive: { getppid() == parent }) else { return nil }
        return try? decision(allow)
    }

    static func answer(to ask: AgentAsk, paths: HubPaths, token: String, before deadline: TimeInterval,
                       alive: () -> Bool) -> Bool? {
        let start = min(deadline, LocalSocket.now + 1)
        guard let frame = try? AgentWire.encode(ask, token: token),
              let fd = try? LocalSocket.connect(to: paths, at: paths.agentSocketPath, before: start) else { return nil }
        // Closing is also how Arrive learns that this request is over.
        defer { Darwin.close(fd) }
        guard (try? LocalSocket.sendFrame(fd, frame, limit: AgentWire.askLimit, before: start)) != nil else { return nil }
        while alive() {
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let left = deadline - LocalSocket.now
            guard left > 0 else { return nil }
            let ready = poll(&item, 1, Int32(min(left, 0.5) * 1000) + 1)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, let line = try? LocalSocket.readLine(fd, limit: AgentWire.limit, before: LocalSocket.now + 1)
            else { return nil }
            return AgentWire.decodeAnswer(line, to: ask.id)
        }
        return nil
    }

    static func decision(_ allow: Bool) throws -> Data {
        var decision = ["behavior": allow ? "allow" : "deny"]
        if !allow { decision["message"] = "The user denied this request in Arrive." }
        return try JSONSerialization.data(withJSONObject:
            ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]], options: .sortedKeys)
    }

    /// Reads to the end even when nothing is kept, so the agent's writer
    /// never breaks on a large request.
    private static func input(before deadline: TimeInterval) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var data: Data? = Data()
        while (try? LocalSocket.wait(STDIN_FILENO, for: POLLIN | POLLHUP, before: deadline)) != nil {
            let count = read(STDIN_FILENO, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            if let size = data?.count, size + count > 1_048_576 { data = nil }
            data?.append(bytes, count: count)
        }
        return nil
    }
}
