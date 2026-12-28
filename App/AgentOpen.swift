import AppKit
import ArriveIPC

extension AgentRow {
    /// The exact conversation, where its app has a link to one.
    var link: URL? {
        AgentOpen.threadURL(provider: provider, application: application, session: session, conversation: conversation)
    }

    /// Set where a click brings only the app forward, with whatever chat was
    /// open last. Antigravity, ZCode, OpenCode and Cursor have no link to an
    /// existing chat. "Its app" is one that Arrive doesn't know by name.
    var opensOnly: String? {
        guard canOpen, link == nil else { return nil }
        guard let application else { return "its app" }
        guard AgentOpen.tabScript(application: application, tty: tty) == nil else { return nil }
        return provider.info.apps.first { $0.id == application }?.name ??
            ["com.apple.Terminal": "Terminal", "com.googlecode.iterm2": "iTerm2"][application] ?? "its app"
    }
}

/// Opening a row is the only path to these Automation requests. Never open
/// a URL from a hook, search terminal output, or type into a session.
@MainActor
enum AgentOpen {
    // A new process may have reused the PID since the event arrived. For
    // older packets without a PID, only a known explicit bundle can match.
    nonisolated static func matches(_ row: AgentRow, pid: Int32, bundle: String?, launched: Date?) -> Bool {
        guard pid > 1, launched.map({ $0 <= row.since }) ?? true else { return false }
        if let expected = row.applicationPID, expected != pid { return false }
        if let application = row.application { return application == bundle }
        return row.applicationPID != nil
    }

    private static func matches(_ row: AgentRow, _ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.activationPolicy == .regular &&
            matches(row, pid: app.processIdentifier, bundle: app.bundleIdentifier, launched: app.launchDate)
    }

    static func isFrontmost(_ row: AgentRow) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        return matches(row, app)
    }

    @discardableResult
    static func open(_ row: AgentRow) -> Bool {
        let candidate: NSRunningApplication?
        if let pid = row.applicationPID {
            candidate = NSRunningApplication(processIdentifier: pid)
        } else if let bundle = row.application {
            candidate = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
        } else {
            return false
        }
        guard let app = candidate, matches(row, app) else { return false }
        if let thread = row.link, let destination = app.bundleURL {
            // Specify the recipient. Never give the session ID to an unrelated
            // application registered as the default URL scheme handler. This
            // reports success for a link the app ignores. It still comes forward.
            NSWorkspace.shared.open([thread], withApplicationAt: destination, configuration: .init()) { _, error in
                if error != nil { DispatchQueue.main.async { app.activate() } }
            }
            return true
        }
        guard SourceOpen.front(app) else { return false }
        if let bundle = row.application { selectTab(application: bundle, tty: row.tty) }
        return true
    }

    static func selectTab(application: String, tty: String?) {
        guard let script = tabScript(application: application, tty: tty) else { return }
        // A denied prompt, missing tab or timeout leaves the app in front.
        // Never let a slow terminal block the notch's main animation loop.
        Task.detached(priority: .userInitiated) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", "with timeout of 2 seconds\n" + script + "\nend timeout"]
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try? task.run()
        }
    }

    nonisolated static func threadURL(provider: AgentProvider, application: String?, session: String, conversation: String? = nil) -> URL? {
        // The form that Claude's app gives out for its own conversations.
        // Never use its "resume" link, which copies the conversation.
        if provider == .claude, application == "com.anthropic.claudefordesktop",
           let conversation, AgentPacket.isConversation(conversation) {
            return URL(string: "claude://claude.ai/epitaxy/" + conversation)
        }
        guard provider == .codex, application == "com.openai.codex",
              let uuid = UUID(uuidString: session), uuid.uuidString.lowercased() == session.lowercased()
        else { return nil }
        return URL(string: "codex://threads/" + uuid.uuidString.lowercased())
    }

    nonisolated static func tabScript(application: String, tty: String?) -> String? {
        guard let tty, tty.hasPrefix("/dev/ttys"), tty.utf8.count == 12,
              tty.utf8.suffix(3).allSatisfy({ (48...57).contains($0) }) else { return nil }
        switch application {
        case "com.apple.Terminal":
            return """
            tell application id "com.apple.Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        if tty of t is "\(tty)" then
                            set selected tab of w to t
                            set miniaturized of w to false
                            set index of w to 1
                            return
                        end if
                    end repeat
                end repeat
            end tell
            """
        case "com.googlecode.iterm2":
            return """
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is "\(tty)" then
                                select s
                                select t
                                select w
                                return
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            """
        default: return nil
        }
    }
}
