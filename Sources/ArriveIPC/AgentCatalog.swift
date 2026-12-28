import Foundation

/// Everything Arrive knows about one agent. A new agent is a case in
/// `AgentProvider`, an entry below, and a test with sample payloads.
public struct AgentInfo: Sendable {
    public let name: String
    public let badge: AgentBadgeLook
    /// Its own Mac apps. Empty if it only runs in a terminal.
    public var apps: [App] = []
    /// Program names that mean it is installed.
    public let commands: [String]
    /// A settings folder in the home folder that also means "installed".
    /// Only for agents where nothing else is known to create that folder.
    public var folder: String? = nil
    /// Whether a process above the hook is the agent itself.
    let isProcess: @Sendable (_ name: String, _ path: String) -> Bool
    public let settings: AgentSettingsFile
    /// The events Arrive asks for, by the agent's own name for each.
    public let hooks: [AgentHookEvent]
    /// How long our hook may take. Agents wait for their hooks, so those end
    /// within the 200 ms budget.
    public var limit = 150
    /// What only the person can do after connecting.
    public let nextStep: String
    /// Its app reads hooks only when it starts.
    public var restarts = false
    /// The same in the list of agents, until the first event arrives.
    public let firstEvent: String
    public var reportsUsage = false
    public var takesAnswers = false
    /// Opening the agent hides the mark: nothing says how a request ended.
    public var openingAnswers = false
    /// Nothing says when somebody stops a turn. After five quiet minutes the
    /// row says "No news", and after this it ends. A request keeps calling until
    /// somebody has been to the agent's app.
    public var quietLimit: TimeInterval? = nil
    /// Its helpers are sessions of their own that never have a prompt.
    public var startsWithPrompt = false

    public struct App: Sendable {
        public let id, name: String
    }

    /// The agent's names for tools that the row can describe, and ours.
    var tools: [String: String] = [:]
    /// Rewrites a payload with other field names into ours, or drops it.
    var adapt: (@Sendable ([String: Any]) -> [String: Any]?)? = nil
    /// Events that only `adapt` can produce.
    var alsoSends: Set<String> = []
    /// What the person should know that Arrive can't see.
    public var gap: String? = nil

    /// Our own names for the events that can arrive.
    var events: Set<String> { Set(hooks.map(\.event)).union(alsoSends) }

    /// One agent's payload in the shape of Claude's, which the rest of Arrive
    /// reads. Nothing is added that the agent didn't say.
    func canonical(_ payload: [String: Any]) -> [String: Any]? {
        guard let name = (payload["hook_event_name"] ?? payload["hookEventName"]) as? String,
              // Some write a name differently in the settings and in the payload.
              let event = hooks.first(where: { $0.name.lowercased() == name.lowercased() })?.event else { return nil }
        // Cursor also runs the hooks in Claude's settings.
        if payload["cursor_version"] != nil, settings.format != .flat { return nil }
        var hook = payload
        hook["hook_event_name"] = event
        if let adapt {
            guard let adapted = adapt(hook) else { return nil }
            hook = adapted
        }
        if let tool = hook["tool_name"] as? String, let ours = tools[tool] { hook["tool_name"] = ours }
        return hook
    }
}

public struct AgentHookEvent: Sendable {
    /// The agent's name for it, as written in its settings.
    public let name: String
    /// Ours. The first agents here use the same names as Claude.
    public let event: String
}

/// Two letters or a symbol on a coloured square. Not a logo.
public struct AgentBadgeLook: Sendable {
    public enum Mark: Sendable { case letters(String), symbol(String) }
    public let mark: Mark
    public let red, green, blue: Double
    public var dark = false
}

public struct AgentSettingsFile: Sendable {
    public enum Format: Sendable {
        /// Claude's: { "hooks": { event: [ { "hooks": [handler] } ] } }
        case groups
        /// The same one level down, in "events", behind one switch for all.
        case switchedGroups
        /// Antigravity's: { "arrive": { event: … } }, one name per owner. Tool
        /// events have groups with a matcher, the others plain handlers.
        case named
        /// Claude's groups without anything around them.
        case topLevel
        /// Cursor's: { "version": 1, "hooks": { event: [handler] } }
        case flat
        /// One file that is entirely Arrive's, each in its agent's own form.
        case plugin, copilotFile, kiroFile
        /// Sections at the end of a file with everything else.
        case toml
    }
    /// From the home folder down.
    public let folders: [String]
    public let file: String
    public let format: Format
    /// The agent's name for the time limit, and one second in its unit.
    public var timeout: (key: String, second: Int) = ("timeout", 1)
    /// Whether the agent can go on without waiting for the hook.
    public var background = false
    /// What our hook prints. Nothing, unless the agent wants an answer.
    public var reply: String? = nil
    /// A setting at the top that turns off every hook when it is true.
    public var offSwitch: String? = nil
}

public extension AgentProvider {
    var info: AgentInfo { Self.table[self]! }

    private static let table = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.entry) })

    private static func same(_ names: String...) -> [AgentHookEvent] {
        names.map { AgentHookEvent(name: $0, event: $0) }
    }

    private static let common = same(
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
        "SubagentStart", "SubagentStop", "Stop", "Interrupt", "SessionEnd")

    private var entry: AgentInfo {
        switch self {
        case .claude:
            return AgentInfo(
                name: "Claude",
                badge: AgentBadgeLook(mark: .letters("Cl"), red: 0.80, green: 0.35, blue: 0.20),
                apps: [.init(id: AgentPacket.claudeApp, name: "Claude")],
                commands: ["claude"], folder: ".claude",
                // Native installations may put the executable under a version number.
                isProcess: { name, path in name == "claude" || path.contains("/claude/versions/") },
                settings: AgentSettingsFile(folders: [".claude"], file: "settings.json", format: .groups, background: true),
                hooks: Self.common + Self.same(
                    "PostToolUseFailure", "PermissionDenied", "Notification", "Elicitation", "ElicitationResult",
                    "TaskCreated", "TaskCompleted", "StopFailure"),
                nextStep: "Start a new Claude session.",
                firstEvent: "Start a new Claude session. Waiting for the first event.",
                reportsUsage: true,
                // Claude's own question works while its hook waits. Codex hides its own.
                takesAnswers: true)
        case .codex:
            return AgentInfo(
                name: "Codex",
                badge: AgentBadgeLook(mark: .symbol("terminal"), red: 0.95, green: 0.95, blue: 0.95, dark: true),
                apps: [.init(id: "com.openai.codex", name: "Codex")],
                commands: ["codex"], folder: ".codex",
                isProcess: { name, _ in name == "codex" },
                settings: AgentSettingsFile(folders: [".codex"], file: "hooks.json", format: .groups, background: true),
                hooks: Self.common,
                nextStep: "Approve Arrive in Codex → Settings → Hooks.",
                firstEvent: "In Codex, open Settings → Hooks and approve Arrive.",
                reportsUsage: true, openingAnswers: true)
        case .zcode:
            return AgentInfo(
                name: "ZCode",
                badge: AgentBadgeLook(mark: .letters("Z"), red: 0.16, green: 0.38, blue: 0.85),
                apps: [.init(id: "dev.zcode.app", name: "ZCode")],
                commands: ["zcode"], folder: ".zcode",
                // A Node script outside its app.
                isProcess: { name, _ in name == "node" || name.lowercased().hasPrefix("zcode") },
                // ZCode's background hooks overtake each other, even a prompt
                // and its end. arrivectl returns within 150 ms, so it can wait.
                settings: AgentSettingsFile(folders: [".zcode", "cli"], file: "config.json", format: .switchedGroups,
                                            timeout: ("timeoutMs", 1000)),
                // ZCode refuses a whole settings file with a name it doesn't know.
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
                                 "PostToolUse", "PostToolUseFailure", "Stop"),
                nextStep: "Quit and reopen ZCode.",
                restarts: true,
                firstEvent: "Quit and reopen ZCode. Waiting for the first event.",
                openingAnswers: true, quietLimit: 3_600)
        case .opencode:
            return AgentInfo(
                name: "OpenCode",
                badge: AgentBadgeLook(mark: .letters("Oc"), red: 0.36, green: 0.36, blue: 0.36),
                apps: [.init(id: "ai.opencode.desktop", name: "OpenCode")],
                commands: ["opencode"], folder: ".config/opencode",
                // It names the one it installs for itself "opencode-cli".
                isProcess: { name, _ in name.hasPrefix("opencode") },
                settings: AgentSettingsFile(folders: [".config", "opencode", "plugins"], file: "arrive.js", format: .plugin),
                hooks: Self.common + Self.same("StopFailure"),
                // Arrive's plugin reports from its own queue. Nothing waits for
                // it, and finding the app behind it can take longer on a busy Mac.
                limit: 900,
                nextStep: "Quit and reopen OpenCode.",
                restarts: true,
                firstEvent: "Quit and reopen OpenCode. Waiting for the first event.")
        case .antigravity:
            return AgentInfo(
                name: "Antigravity",
                badge: AgentBadgeLook(mark: .letters("Ag"), red: 0.10, green: 0.50, blue: 0.45),
                apps: [.init(id: "com.google.antigravity", name: "Antigravity"),
                       .init(id: "com.google.antigravity-ide", name: "Antigravity IDE")],
                commands: ["agy"],
                // The app and the IDE run hooks from this server, the CLI itself.
                isProcess: { name, _ in name.hasPrefix("language_server") || name == "agy" },
                // One file for the app, the IDE and the CLI. An empty object is
                // the documented way to leave every decision as it is.
                settings: AgentSettingsFile(folders: [".gemini", "config"], file: "hooks.json", format: .named, reply: "{}"),
                hooks: Self.same("SessionStart", "PreToolUse", "PostToolUse", "Stop") +
                    [AgentHookEvent(name: "PreInvocation", event: "UserPromptSubmit")],
                nextStep: "Quit and reopen Antigravity.",
                restarts: true,
                firstEvent: "Quit and reopen Antigravity. Waiting for the first event.",
                tools: ["run_command": "Bash", "read_file": "Read", "write_file": "Write", "edit_file": "Edit",
                        "search_web": "WebSearch", "ask_question": "AskUserQuestion", "invoke_subagent": "Agent"],
                adapt: AgentPayload.antigravity,
                alsoSends: ["Working", "StopFailure", "Interrupt", "SubagentStart", "SubagentStop"],
                gap: "Antigravity doesn’t say when it waits for your approval.")
        case .qwen:
            return AgentInfo(
                name: "Qwen Code",
                badge: AgentBadgeLook(mark: .letters("Qw"), red: 0.38, green: 0.27, blue: 0.86),
                commands: ["qwen"],
                isProcess: { name, _ in name == "qwen" || name == "node" },
                // It can run hooks in the background, but then they may
                // overtake each other, like ZCode's.
                settings: AgentSettingsFile(folders: [".qwen"], file: "settings.json", format: .groups, offSwitch: "disableAllHooks"),
                // PermissionDenied can come before a question about the same
                // call, so it says nothing certain.
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                                 "PermissionRequest", "Notification", "SubagentStart", "SubagentStop", "Stop", "StopFailure", "SessionEnd"),
                nextStep: "Start a new Qwen Code session.",
                firstEvent: "Start a new Qwen Code session. Waiting for the first event.",
                openingAnswers: true,
                tools: ["run_shell_command": "Bash", "read_file": "Read", "read_many_files": "Read", "list_directory": "List",
                        "write_file": "Write", "edit": "Edit", "glob": "Glob", "grep_search": "Grep", "web_fetch": "WebFetch",
                        "web_search": "WebSearch", "ask_user_question": "AskUserQuestion"],
                adapt: AgentPayload.withoutRepeatedRequest)
        case .qoder:
            return AgentInfo(
                name: "Qoder",
                badge: AgentBadgeLook(mark: .letters("Qo"), red: 0.07, green: 0.55, blue: 0.33),
                commands: ["qoder", "qodercli"],
                isProcess: { name, _ in name.hasPrefix("qoder") || name == "node" },
                settings: AgentSettingsFile(folders: [".qoder"], file: "settings.json", format: .groups, offSwitch: "disableAllHooks"),
                // QueryEnd also says when somebody stopped a turn.
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                                 "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd") +
                    [AgentHookEvent(name: "QueryEnd", event: "Interrupt")],
                nextStep: "Start a new Qoder session.",
                firstEvent: "Start a new Qoder session. Waiting for the first event.",
                openingAnswers: true,
                adapt: AgentPayload.qoder)
        case .droid:
            return AgentInfo(
                name: "Droid",
                badge: AgentBadgeLook(mark: .letters("Dr"), red: 0.85, green: 0.42, blue: 0.05),
                commands: ["droid"],
                isProcess: { name, _ in name == "droid" },
                settings: AgentSettingsFile(folders: [".factory"], file: "hooks.json", format: .topLevel, offSwitch: "hooksDisabled"),
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "SessionEnd"),
                nextStep: "Start a new Droid session.",
                firstEvent: "Start a new Droid session. Waiting for the first event.",
                openingAnswers: true, startsWithPrompt: true,
                tools: ["Execute": "Bash", "Create": "Write", "ApplyPatch": "Edit", "LS": "List", "FetchUrl": "WebFetch"],
                gap: "Droid’s own helpers don’t show when they need you.")
        case .gemini:
            return AgentInfo(
                name: "Gemini CLI",
                badge: AgentBadgeLook(mark: .letters("Ge"), red: 0.20, green: 0.45, blue: 0.95),
                commands: ["gemini"],
                isProcess: { name, _ in name == "gemini" || name == "node" },
                settings: AgentSettingsFile(folders: [".gemini"], file: "settings.json", format: .groups, timeout: ("timeout", 1000)),
                hooks: Self.same("SessionStart", "Notification", "SessionEnd") + [
                    AgentHookEvent(name: "BeforeAgent", event: "UserPromptSubmit"), AgentHookEvent(name: "AfterAgent", event: "Stop"),
                    AgentHookEvent(name: "BeforeTool", event: "PreToolUse"), AgentHookEvent(name: "AfterTool", event: "PostToolUse")],
                nextStep: "Start a new Gemini CLI session.",
                firstEvent: "Start a new Gemini CLI session. Waiting for the first event.",
                openingAnswers: true, quietLimit: 3_600,
                tools: ["run_shell_command": "Bash", "read_file": "Read", "read_many_files": "Read", "list_directory": "List",
                        "write_file": "Write", "replace": "Edit", "glob": "Glob", "grep_search": "Grep", "web_fetch": "WebFetch",
                        "google_web_search": "WebSearch", "ask_user": "AskUserQuestion"],
                adapt: AgentPayload.gemini,
                gap: "Gemini CLI doesn’t say when you stop it. After a few minutes without news, its task says so.")
        case .copilot:
            return AgentInfo(
                name: "Copilot",
                badge: AgentBadgeLook(mark: .letters("Co"), red: 0.43, green: 0.25, blue: 0.70),
                commands: ["copilot"],
                isProcess: { name, _ in name == "copilot" || name == "node" },
                settings: AgentSettingsFile(folders: [".copilot", "hooks"], file: "arrive.json", format: .copilotFile,
                                            timeout: ("timeoutSec", 1)),
                // Its PermissionRequest comes before its own rules decide, and a
                // failed PreToolUse would deny the tool. Neither is used.
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "Stop", "SessionEnd") + [
                    AgentHookEvent(name: "ErrorOccurred", event: "StopFailure"), AgentHookEvent(name: "notification", event: "Notification")],
                nextStep: "Start a new Copilot session.",
                firstEvent: "Start a new Copilot session. Waiting for the first event.",
                openingAnswers: true, quietLimit: 3_600,
                adapt: AgentPayload.copilot,
                gap: "Copilot doesn’t say when you stop it. After a few minutes without news, its task says so.")
        case .kiro:
            return AgentInfo(
                name: "Kiro",
                badge: AgentBadgeLook(mark: .letters("Ki"), red: 0.55, green: 0.20, blue: 0.85),
                // Only the CLI reads hooks from the home folder, not Kiro's app.
                commands: ["kiro-cli"],
                isProcess: { name, _ in name.hasPrefix("kiro") },
                settings: AgentSettingsFile(folders: [".kiro", "hooks"], file: "arrive.json", format: .kiroFile),
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop", "SessionEnd"),
                nextStep: "Start a new Kiro CLI session.",
                firstEvent: "Start a new Kiro CLI session. Waiting for the first event.",
                openingAnswers: true, quietLimit: 3_600,
                tools: ["execute_bash": "Bash", "fs_read": "Read", "read_file": "Read", "fs_write": "Write", "grep": "Grep", "glob": "Glob",
                        "web_fetch": "WebFetch", "web_search": "WebSearch"],
                adapt: AgentPayload.flat,
                gap: "Kiro doesn’t say when you stop it. After a few minutes without news, its task says so.")
        case .kimi:
            return AgentInfo(
                name: "Kimi Code",
                badge: AgentBadgeLook(mark: .letters("Km"), red: 0.10, green: 0.10, blue: 0.12),
                commands: ["kimi"],
                isProcess: { name, _ in name.hasPrefix("kimi") || name == "node" },
                settings: AgentSettingsFile(folders: [".kimi-code"], file: "config.toml", format: .toml),
                hooks: Self.same("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                                 "PermissionRequest", "Stop", "StopFailure", "Interrupt", "SessionEnd") +
                    // Allowed or not, the request is over.
                    [AgentHookEvent(name: "PermissionResult", event: "PermissionDenied")],
                nextStep: "Start a new Kimi Code session.",
                firstEvent: "Start a new Kimi Code session. Waiting for the first event.",
                adapt: AgentPayload.kimi)
        case .cursor:
            return AgentInfo(
                name: "Cursor",
                badge: AgentBadgeLook(mark: .letters("Cu"), red: 0.25, green: 0.27, blue: 0.30),
                // Its newest versions are called Grok Build, with the same ID.
                apps: [.init(id: "com.todesktop.230313mzl4w4u92", name: "Cursor")],
                commands: ["cursor-agent"],
                isProcess: { name, _ in name.lowercased().hasPrefix("cursor") || name.hasPrefix("Grok Build") },
                settings: AgentSettingsFile(folders: [".cursor"], file: "hooks.json", format: .flat),
                // Its other hooks decide something, and block on an answer
                // they don't understand. These can't.
                hooks: [AgentHookEvent(name: "beforeSubmitPrompt", event: "UserPromptSubmit"),
                        AgentHookEvent(name: "postToolUse", event: "PostToolUse"),
                        AgentHookEvent(name: "postToolUseFailure", event: "PostToolUseFailure"),
                        AgentHookEvent(name: "stop", event: "Stop"), AgentHookEvent(name: "sessionEnd", event: "SessionEnd")],
                nextStep: "Quit and reopen Cursor.",
                restarts: true,
                firstEvent: "Quit and reopen Cursor. Waiting for the first event.",
                startsWithPrompt: true,
                tools: ["Shell": "Bash"],
                adapt: AgentPayload.cursor,
                alsoSends: ["StopFailure", "Interrupt"],
                gap: "Cursor doesn’t say when it needs you, only when it works and when it’s done.")
        }
    }
}
