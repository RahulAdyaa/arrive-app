import Foundation

public enum AgentProvider: String, Codable, CaseIterable, Hashable, Sendable {
    case claude, codex, zcode, opencode, antigravity, qwen, qoder, droid, gemini, copilot, kiro, kimi, cursor
}

/// The only data allowed to cross from a local hook into the app. No raw hook
/// payload, tool inputs, transcript location or reply slot. The environment
/// gives one checked value, the conversation in Claude's own app.
public struct AgentPacket: Codable, Equatable, Sendable {
    public let provider: AgentProvider
    public let session: String
    public let event: String
    public let at: Date
    public let owner: Int32
    public let applicationPID: Int32?
    public let application, tty, project, title, tool, helper, request, reason, task: String?
    public let completed: Bool?
    public let turn: String?
    public let conversation: String?
    /// From the agent's own list, if it keeps one.
    public let steps: AgentSteps?
    /// "npm install", from a short list of names. Nothing else of a command.
    public let command: String?
    /// The task is no longer on the list.
    public let removed: Bool?
    /// The agent's app asked this itself, so nobody's task starts here.
    public let own: Bool?

    public init(provider: AgentProvider, session: String, event: String, at: Date = .now,
                owner: Int32 = 0, application: String? = nil, tty: String? = nil,
                project: String? = nil, title: String? = nil, tool: String? = nil,
                helper: String? = nil, request: String? = nil, reason: String? = nil,
                task: String? = nil, completed: Bool? = nil, turn: String? = nil,
                applicationPID: Int32? = nil, conversation: String? = nil,
                steps: AgentSteps? = nil, command: String? = nil, removed: Bool? = nil,
                own: Bool? = nil) {
        self.provider = provider
        self.session = session
        self.event = event
        self.at = at
        self.owner = owner
        self.applicationPID = applicationPID
        self.application = application
        self.tty = tty
        self.project = project
        self.title = title
        self.tool = tool
        self.helper = helper
        self.request = request
        self.reason = reason
        self.task = task
        self.completed = completed
        self.turn = turn
        self.conversation = conversation
        self.steps = steps
        self.command = command
        self.removed = removed
        self.own = own
    }

    public static func events(for provider: AgentProvider) -> Set<String> { provider.info.events }

    private static let tools: Set<String> = [
        "request_user_input", "AskUserQuestion", "Bash", "shell", "shell_command", "exec_command",
        "write_stdin", "Read", "read_file", "list_dir", "Grep", "Glob", "List", "Write", "Edit", "MultiEdit", "NotebookEdit",
        "apply_patch", "Agent", "Task", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet",
        "WebSearch", "WebFetch", "web_search", "update_plan", "TodoWrite", "spawn_agent", "wait_agent", "ExitPlanMode"
    ]
    private static let reasons: Set<String> = [
        "permission_prompt", "idle_prompt", "auth_success", "elicitation_dialog", "auth_required",
        "elicitation_url_dialog", "agent_needs_input"
    ]

    static let claudeApp = "com.anthropic.claudefordesktop"

    /// The app's own ID of a local conversation, not Claude Code's session ID.
    public static func isConversation(_ text: String) -> Bool {
        guard text.utf8.count == 42, text.hasPrefix("local_"), let id = UUID(uuidString: String(text.dropFirst(6))) else { return false }
        return text == "local_" + id.uuidString.lowercased()
    }

    static func identifier(_ value: Any?) -> String? {
        guard let text = value as? String, (1...128).contains(text.utf8.count),
              text.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return text
    }

    // Bound work before Unicode processing. Discard paths, URLs, shell snippets,
    // control/format characters and common secret patterns instead of redacting.
    private static func label(_ text: String?, project: Bool = false) -> String? {
        guard let text, text.utf8.count <= 1_024 else { return nil }
        let clean = text.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, clean != ".", clean != "..",
              clean.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              clean.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:=$|&;<>~`")) == nil
        else { return nil }
        let lower = clean.lowercased()
        guard !["password", "secret", "token", "api key", "api_key", "api-key", "bearer ",
                "private key", "sk-", "ghp_", "github_pat_", "akia"].contains(where: lower.contains)
        else { return nil }
        if !project {
            guard lower.range(of: #"(^|\s)(sudo|curl|wget|git|npm|yarn|pnpm|ssh|bash|zsh|sh|rm|ls|cd|python3?|docker|brew|cargo)\s|(^|\s)--?\w|[\w.-]+@\w|[\w-]{32,}"#, options: .regularExpression) == nil
            else { return nil }
        }
        let clipped = String(clean.prefix(60)).trimmingCharacters(in: .whitespaces)
        return clipped.utf8.count <= 256 ? clipped : nil
    }

    /// The folder a person would recognize. Claude's Mac app starts chats in
    /// "scratch-<date>-<id>" and Codex in "Documents/Codex/<date>/<prompt>".
    private static func folder(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count < 4096 else { return nil }
        var parts = path.split(separator: "/").map(String.init)
        // A Claude worktree has a random name inside the real project.
        if parts.count > 3, Array(parts.suffix(3).prefix(2)) == [".claude", "worktrees"] { parts.removeLast(3) }
        guard let name = parts.last else { return nil }
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let date = #"^\d{4}-\d{2}-\d{2}$"#
        if parts.count > 2, parts[parts.count - 3] == "Codex", matches(parts[parts.count - 2], date) { return nil }
        // A long run of hex digits, or eight or more with nothing else.
        let madeUp = [#"^scratch-\d{4}-\d{2}-\d{2}"#, #"(?=[a-f]*\d)[0-9a-f]{12}"#,
                      #"^(?=.*\d)(?=([-_]*[0-9a-f]){8})[-_0-9a-f]+$"#]
        return madeUp.contains { matches(name, $0) } ? nil : name
    }

    /// Codex's app asks for a suggested next message as if a person had, and
    /// marks that only in the words. Someone who quotes them later in a prompt
    /// still has a task.
    private static func isCodexsOwn(_ prompt: Any?) -> Bool {
        (prompt as? String)?.prefix(200).drop(while: \.isWhitespace).hasPrefix("This is an app-generated request") == true
    }

    /// Codex tidies its own memory in these folders, also as if somebody asked.
    private static func isCodexsMemory(_ path: Any?) -> Bool {
        guard let path = path as? String, path.utf8.count < 4096 else { return false }
        let parts = path.split(separator: "/")
        return zip(parts, parts.dropFirst()).contains { $0 == ".codex" && ["memories", "memories_v2"].contains($1) }
    }

    var valid: Bool {
        guard Self.events(for: provider).contains(event),
              Self.identifier(session) != nil, owner >= 0,
              [helper, request, task, turn].compactMap({ $0 }).allSatisfy({ Self.identifier($0) != nil }),
              project == Self.label(project, project: true), title == Self.label(title),
              tool.map(Self.tools.contains) ?? true, reason.map(Self.reasons.contains) ?? true,
              application.map(AgentOrigin.applications.contains) ?? true,
              applicationPID.map({ $0 > 1 && $0 != owner }) ?? true,
              conversation.map({ provider == .claude && application == Self.claudeApp && Self.isConversation($0) }) ?? true,
              steps?.valid ?? true,
              command.map({ tool.map(AgentCommand.tools.contains) == true && AgentCommand.valid($0) }) ?? true,
              own.map({ $0 && provider == .codex && event == "UserPromptSubmit" && title == nil }) ?? true,
              tty.map(AgentOrigin.isTTY) ?? true else { return false }
        return true
    }

    static func extract(_ data: Data, provider: AgentProvider, origin: AgentOrigin) -> AgentPacket? {
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hook = provider.info.canonical(payload),
              let session = identifier(hook["session_id"]),
              let event = hook["hook_event_name"] as? String else { return nil }
        // Older versions of Codex report their own reviewer as the chat's next
        // turn, which never ends. https://github.com/openai/codex/issues/40802
        if provider == .codex, hook["model"] as? String == "codex-auto-review" { return nil }
        if provider == .codex, isCodexsMemory(hook["cwd"]) { return nil }
        let own = provider == .codex && event == "UserPromptSubmit" && isCodexsOwn(hook["prompt"])
        let helper = identifier(hook["agent_id"])
        // Dropping a malformed helper ID must never turn it into a parent turn.
        if let value = hook["agent_id"], !(value is NSNull), helper == nil { return nil }
        let project = (hook["cwd"] as? String).flatMap(folder)
        let tool = (hook["tool_name"] as? String).flatMap { tools.contains($0) ? $0 : nil }
        let reason = (hook["notification_type"] as? String).flatMap { reasons.contains($0) ? $0 : nil }
        let input = hook["tool_input"] as? [String: Any]
        let isTask = event == "PostToolUse" && tool == "TaskUpdate"
        let task = identifier(hook["task_id"]) ?? (isTask ? identifier(input?["taskId"]) : nil)
        let done = event == "TaskCompleted" || (isTask && input?["status"] as? String == "completed")
        // Counted and named here, so neither the list nor the command goes on.
        let steps = event == "PostToolUse" && helper == nil ? AgentProgress.steps(hook["tool_name"] as? String, input) : nil
        let command = event == "PreToolUse" && tool.map(AgentCommand.tools.contains) == true ? AgentCommand.name(input) : nil
        var title: String?
        if helper == nil, !own {
            // A notification's title is about itself, not the session.
            title = label((hook["session_title"] ?? (event == "Notification" ? nil : hook["title"])) as? String)
            if title == nil, ["UserPromptSubmit", "Working"].contains(event), let prompt = hook["prompt"] as? String {
                title = label(String(prompt.prefix(1025).prefix(while: { !$0.isNewline })))
            }
        }
        let packet = Self(provider: provider, session: session, event: event,
                          owner: origin.owner, application: origin.application, tty: origin.tty,
                          project: label(project, project: true), title: title, tool: tool, helper: helper,
                          request: identifier(hook["tool_use_id"] ?? hook["call_id"]), reason: reason,
                          task: task, completed: task == nil ? nil : done,
                          turn: identifier(hook["turn_id"] ?? hook["prompt_id"] ?? hook["turnId"]),
                          applicationPID: origin.applicationPID, conversation: origin.conversation,
                          steps: steps, command: command,
                          removed: isTask && task != nil && input?["status"] as? String == "deleted" ? true : nil,
                          own: own ? true : nil)
        return packet.valid ? packet : nil
    }
}
