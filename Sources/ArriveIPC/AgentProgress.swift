import Foundation

/// How far an agent is in its own list. Two numbers, never what the steps are.
public struct AgentSteps: Codable, Equatable, Sendable {
    public let done, total: Int
    public init(done: Int, total: Int) { self.done = done; self.total = total }
    var valid: Bool { (0...999).contains(total) && (0...total).contains(done) }
}

/// Counts the list that an agent keeps for itself, in the message its hook
/// sends anyway. A list that isn't understood completely counts as none.
enum AgentProgress {
    static let lists: Set<String> = [
        "TodoWrite", "update_plan", "write_todos", "todo_write", "todowrite", "TodoList", "SetTodoList", "update_todo"]

    static func steps(_ tool: String?, _ input: [String: Any]?) -> AgentSteps? {
        // "merge" says that only the changed entries are here.
        guard let tool, lists.contains(tool), let input, input["merge"] as? Bool != true,
              let list = input["todos"] ?? input["plan"] else { return nil }
        let states: [String]
        if let entries = list as? [[String: Any]] {
            states = entries.compactMap { $0["status"] as? String }
            guard states.count == entries.count else { return nil }
        } else if let text = list as? String, text.utf8.count <= 100_000 {
            states = text.split(whereSeparator: \.isNewline).compactMap(state)
            guard !states.isEmpty else { return nil }
        } else { return nil }
        var done = 0, total = 0
        for state in states {
            switch state {
            case "completed", "done": done += 1; total += 1
            case "pending", "in_progress", "blocked": total += 1
            case "cancelled": break
            default: return nil
            }
        }
        let steps = AgentSteps(done: done, total: total)
        return steps.valid ? steps : nil
    }

    /// "- [x] …" or "2. [in_progress] …"
    private static func state(_ line: Substring) -> String? {
        guard let mark = line.range(of: #"^\s*([-*+]|\d+[.)])\s+\[[ xX_a-z]{1,12}\]"#, options: .regularExpression),
              let open = line[mark].firstIndex(of: "[") else { return nil }
        let text = line[line.index(after: open)..<line.index(before: mark.upperBound)]
        switch text {
        case " ": return "pending"
        case "x", "X": return "completed"
        default: return String(text)
        }
    }
}

/// A short name for a command that takes long: a known program and a known
/// word after it. Arguments, paths and addresses stay in the helper.
enum AgentCommand {
    static let tools: Set<String> = ["Bash", "shell", "shell_command", "exec_command"]

    private static let packages: Set<String> = [
        "install", "i", "ci", "add", "remove", "uninstall", "update", "upgrade", "run", "test", "build", "start", "publish", "exec", "dlx", "create", "init", "audit"]
    private static let known: [String: Set<String>] = [
        "npm": packages, "pnpm": packages, "yarn": packages, "bun": packages, "npx": [], "bunx": [], "node": [], "deno": ["run", "test", "task", "install"],
        "git": ["add", "commit", "push", "pull", "fetch", "clone", "merge", "rebase", "checkout", "switch", "status", "diff", "log", "submodule"],
        "gh": ["pr", "run", "release", "repo", "issue", "workflow", "api"],
        "swift": ["build", "test", "run", "package"], "xcodebuild": ["build", "test", "archive", "clean"], "pod": ["install", "update"],
        "cargo": ["build", "test", "run", "check", "install", "clippy", "fmt", "publish"], "rustup": ["update", "install"],
        "go": ["build", "test", "run", "get", "install", "mod", "vet"],
        "pip": ["install", "uninstall", "download"], "pip3": ["install", "uninstall", "download"],
        "uv": ["sync", "run", "add", "pip", "lock", "tool"], "poetry": ["install", "add", "run", "update", "build"],
        "python": [], "python3": [], "pytest": [], "ruff": [], "mypy": [], "ruby": [], "bundle": ["install", "exec", "update"], "rake": [], "gem": ["install"],
        "php": [], "composer": ["install", "update", "require"], "java": [], "mvn": ["install", "test", "package", "clean", "verify"], "gradle": ["build", "test", "clean"],
        "dotnet": ["build", "test", "run", "restore", "publish"], "flutter": ["build", "test", "run", "pub"], "mix": ["test", "compile"],
        "make": [], "cmake": [], "ninja": [], "bazel": ["build", "test", "run"], "tsc": [], "eslint": [], "prettier": [], "vite": [], "jest": [], "vitest": [], "playwright": ["test", "install"],
        "docker": ["build", "run", "compose", "pull", "push", "exec", "logs"], "kubectl": ["apply", "get", "logs", "delete", "rollout"],
        "terraform": ["init", "plan", "apply", "destroy"], "brew": ["install", "update", "upgrade", "uninstall"],
        "ffmpeg": [], "rsync": [], "sleep": []]

    static func valid(_ name: String) -> Bool {
        let whole = name.hasSuffix(" …") ? String(name.dropLast(2)) : name
        let words = whole.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let next = words.first.flatMap({ known[$0] }) else { return false }
        return words.count == 1 || (words.count == 2 && next.contains(words[1]))
    }

    static func name(_ input: [String: Any]?) -> String? {
        let value = input?["command"] ?? input?["cmd"]
        if let words = value as? [String] {
            // A shell with the whole command as its last word.
            if words.count == 3, words[1].hasPrefix("-"), words[1].hasSuffix("c") { return name(words[2]) }
            return name(words, more: false)
        }
        return (value as? String).flatMap(name)
    }

    private static func name(_ text: String) -> String? {
        var parts = text.prefix(2_048).replacingOccurrences(of: "2>&1", with: "")
            .replacingOccurrences(of: "&&", with: "\n").split(whereSeparator: { "\n;|".contains($0) })
            .map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }.filter { !$0.isEmpty }
        // Going to a folder first is not the work.
        while parts.first?.first == "cd", parts.count > 1 { parts.removeFirst() }
        return parts.first.flatMap { name($0, more: parts.count > 1) }
    }

    private static func name(_ words: [String], more: Bool) -> String? {
        let words = words.drop { $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil }
        guard let first = words.first, let program = first.split(separator: "/").last.map(String.init),
              let next = known[program] else { return nil }
        let word = words.dropFirst().first.flatMap { next.contains($0) ? $0 : nil }
        return ([program, word].compactMap { $0 }).joined(separator: " ") + (more ? " …" : "")
    }
}
