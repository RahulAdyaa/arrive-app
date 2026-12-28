import ArriveIPC
import Darwin
import Foundation

/// Invoked only by an explicit connection or usage change. Never inspect the other
/// provider's configuration, even to decide whether it is installed.
struct AgentConnection: Sendable {
    private let home: URL
    private let executable: URL

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/arrivectl")) {
        self.home = home
        self.executable = executable
    }

    func connect(_ provider: AgentProvider) throws { try change(provider, adding: true) }
    /// Always removes the hooks. Returns false if Claude's status line has
    /// edits that can't be undone safely. It then stays exactly as it was.
    @discardableResult
    func disconnect(_ provider: AgentProvider) throws -> Bool { try change(provider, adding: false) }

    func setClaudeUsage(_ enabled: Bool) throws {
        try change(.claude, adding: enabled, usageOnly: true)
    }

    /// A second hook, only for requests, that waits for a click in Arrive.
    func setAnswers(_ provider: AgentProvider, _ enabled: Bool) throws {
        guard provider.takesAnswers else { throw HubError.invalidSource }
        try change(provider, adding: enabled, answersOnly: true)
    }

    /// At launch. Connected agents reach Arrive through one link, which breaks
    /// when the app is moved. Only an app in use as one repairs it, so a test
    /// copy or an old backup (.app.off) doesn't, and only if its Arrive is gone.
    @discardableResult
    func repairLink() -> Bool {
        guard Self.bundle(of: executable.path)?.pathExtension == "app",
              FileManager.default.isExecutableFile(atPath: executable.path),
              let old = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path),
              Self.isGoneArrive(old) else { return false }
        return (try? relink(from: old)) != nil
    }

    @discardableResult
    private func change(_ provider: AgentProvider, adding: Bool, usageOnly: Bool = false,
                        answersOnly: Bool = false) throws -> Bool {
        let file = provider.info.settings, name = file.file
        guard let dir = try folder(file.folders, of: provider.info.name, creating: adding) else { return true }
        defer { close(dir) }

        if Self.isLink(name, dir) { throw HookSettings.Invalid.link(provider.info.name) }
        let original = try read(name, dir)
        if original == nil && !adding { return true }
        if let ours = HookSettings.ownFile(provider) {
            try changeOwnFile(provider, dir, original, ours, adding: adding)
            return true
        }
        if adding, file.format == .topLevel { try checkNeighbours(of: provider, dir, original) }
        var restored = true
        var data = original ?? Data((file.format == .toml ? "" : "{}").utf8)
        // Disconnect restores the command and removes our hooks in one
        // replacement. Merely connecting never opts into status-line data.
        if usageOnly || (provider == .claude && !adding && !answersOnly) {
            do { data = try HookSettings.statusLine(data, enabled: adding) }
            catch HookSettings.Invalid.status where !usageOnly { restored = false }
        }
        if !usageOnly && !answersOnly {
            data = try HookSettings.edit(data, provider: provider, adding: adding)
        }
        if answersOnly || (!usageOnly && !adding && provider.takesAnswers) {
            data = try HookSettings.edit(data, provider: provider, adding: adding, answers: true)
        }
        if adding { try ensureCommand() }
        guard data != original else { return restored }

        try replace(name, dir, original, with: data)
        return restored
    }

    /// Steps down one folder at a time and never follows a link. Returns nil
    /// if there is nothing to disconnect.
    private func folder(_ names: [String], of agent: String, creating: Bool) throws -> Int32? {
        var dir = open(home.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw HubError.unsafeDirectory }
        for name in names {
            let parent = dir
            defer { close(parent) }
            if creating && mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw HubError.unsafeDirectory }
            dir = openat(parent, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if dir < 0 && !creating && errno == ENOENT { return nil }
            if dir < 0 && Self.isLink(name, parent) { throw HookSettings.Invalid.link(agent) }
            guard dir >= 0 else { throw HubError.unsafeDirectory }
            var info = stat()
            guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                close(dir)
                throw HubError.unsafeDirectory
            }
        }
        return dir
    }

    private static func isLink(_ name: String, _ dir: Int32) -> Bool {
        var info = stat()
        return fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// The whole file is ours or it isn't. Edits to our copy go to a backup.
    private func changeOwnFile(_ provider: AgentProvider, _ dir: Int32, _ original: Data?, _ ours: Data, adding: Bool) throws {
        let name = provider.info.settings.file
        if let original, !HookSettings.isOwnFile(original, provider) { throw HookSettings.Invalid.taken(provider.info.name, name) }
        if adding {
            try ensureCommand()
            if original != ours { try replace(name, dir, original, with: ours) }
        } else if let original {
            if original != ours { try backUp(name, dir, original) }
            guard try read(name, dir) == original, unlinkat(dir, name, 0) == 0 else { throw HubError.unsafeFile }
        }
    }

    /// Droid lets an event in hooks.json replace the same one in settings.json,
    /// and the whole file replace an older one. Never do that to somebody.
    private func checkNeighbours(of provider: AgentProvider, _ dir: Int32, _ original: Data?) throws {
        let info = provider.info
        if original == nil, faccessat(dir, "hooks/hooks.json", F_OK, 0) == 0 { throw HookSettings.Invalid.replaces(info.name) }
        guard let data = try read("settings.json", dir) else { return }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // It may have comments. Without the word there is nothing to replace.
            if data.range(of: Data("\"hooks\"".utf8)) == nil { return }
            throw HookSettings.Invalid.replaces(info.name)
        }
        let hooks = root["hooks"] as? [String: Any] ?? [:]
        if let off = info.settings.offSwitch, hooks[off] as? Bool == true { throw HookSettings.Invalid.off(info.name) }
        guard !info.hooks.contains(where: { hooks[$0.name] != nil }) else { throw HookSettings.Invalid.replaces(info.name) }
    }

    private func backUp(_ name: String, _ dir: Int32, _ data: Data) throws {
        try create(name + ".arrive-" + UUID().uuidString + ".bak", dir, data)
    }

    private func replace(_ name: String, _ dir: Int32, _ original: Data?, with data: Data) throws {
        if let original { try backUp(name, dir, original) }
        let temp = ".arrive-" + UUID().uuidString + ".tmp"
        try create(temp, dir, data)
        defer { unlinkat(dir, temp, 0) }
        // Recheck immediately before replacement. A simultaneous editor wins.
        guard try read(name, dir) == original,
              renameatx_np(dir, temp, dir, name, original == nil ? UInt32(RENAME_EXCL) : 0) == 0
        else { throw HubError.unsafeFile }
    }

    private func read(_ name: String, _ dir: Int32) throws -> Data? {
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw HubError.unsafeFile }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_size <= 2_097_152,
              let data = try file.readToEnd(), data.count == info.st_size
        else { throw HubError.unsafeFile }
        return data
    }

    private func create(_ name: String, _ dir: Int32, _ data: Data) throws {
        let fd = openat(dir, name, O_WRONLY | O_EXCL | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw HubError.unsafeFile }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
        } catch {
            unlinkat(dir, name, 0)
            throw error
        }
    }

    /// A bundle update in place requires no hook edits or new trust hash.
    /// Share this link across providers. Any Arrive that is still there works
    /// for every copy, because they all report to the same private folder.
    /// Never overwrite something else.
    private func ensureCommand() throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw HubError.unsafeFile }
        _ = try HubPaths(directory: link.deletingLastPathComponent())
        guard symlink(executable.path, link.path) != 0 else { return }
        guard errno == EEXIST else { throw HubError.unsafeFile }
        let old = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        if old == executable.path || Self.isWorkingArrive(old) { return }
        guard Self.isGoneArrive(old) else { throw HubError.unsafeFile }
        try relink(from: old)
    }

    private var link: URL { home.appendingPathComponent("Library/Application Support/Arrive/arrivectl") }

    /// Swaps the link in one step, unless somebody changed it meanwhile.
    private func relink(from old: String) throws {
        let temp = link.deletingLastPathComponent().appendingPathComponent(".arrivectl-" + UUID().uuidString)
        guard symlink(executable.path, temp.path) == 0 else { throw HubError.unsafeFile }
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == old,
              rename(temp.path, link.path) == 0 else {
            unlink(temp.path)
            throw HubError.unsafeFile
        }
    }

    /// The app around …/Contents/MacOS/arrivectl. Nil for any other path.
    private static func bundle(of path: String) -> URL? {
        let url = URL(fileURLWithPath: path), parts = url.pathComponents
        guard path.hasPrefix("/"), parts.count > 4, Array(parts.suffix(3)) == ["Contents", "MacOS", "arrivectl"],
              parts[parts.count - 4].contains(".app") else { return nil }
        return url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func isGoneArrive(_ path: String) -> Bool {
        var info = stat()
        return bundle(of: path) != nil && lstat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    private static func isWorkingArrive(_ path: String) -> Bool {
        guard let bundle = bundle(of: path), FileManager.default.isExecutableFile(atPath: path),
              let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return info["CFBundleIdentifier"] as? String == "local.rahuladyaa.Arrive"
    }
}

private enum HookSettings {
    enum Invalid: LocalizedError {
        case format
        case status
        case off(String)
        case taken(String, String)
        case replaces(String)
        case toml(String)
        case link(String)
        var errorDescription: String? {
            switch self {
            case .format: return "Check your agent’s settings and hooks JSON, then try again."
            case .status: return "Check Claude’s statusLine command. Arrive left the file unchanged."
            case .off(let name): return "\(name)’s hooks are turned off, and yours would start too. Turn them on in \(name) first. Arrive changed nothing."
            case .taken(let name, let file): return "\(name) already has another file called \(file). Arrive left it alone."
            case .replaces(let name): return "\(name) has hooks in another file that Arrive’s would replace. Move them to ~/.factory/hooks.json first. Arrive changed nothing."
            case .link(let name): return "\(name)’s settings are a link to another place. Arrive doesn’t follow links, so it changed nothing."
            case .toml(let name): return "\(name)’s config.toml has hooks in a form that Arrive can’t edit safely. Arrive changed nothing."
            }
        }
    }

    // Keep the user's command in the same shell. The first process is a
    // transparent stdin filter. A missing CLI falls back to cat. Only the
    // original command controls the displayed text and exit status. "exec"
    // leaves no shell holding the pipe open while Arrive takes its copy.
    private static let tool = #""$HOME/Library/Application Support/Arrive/arrivectl""#
    private static let filter = tool + " claude-usage"
    private static let silent = filter + " >/dev/null 2>&1 || :"
    private static let prefix = "if [ -x " + tool + " ]; then exec " + filter +
        " --forward 2>/dev/null; else exec /bin/cat; fi | (\n"
    private static let suffix = "\n)"

    static func statusLine(_ data: Data, enabled: Bool) throws -> Data {
        guard let text = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw Invalid.format }
        var root = try Object(text)
        if let raw = root["statusLine"] {
            guard var line = try? Object(raw), let type = line["type"], let value = line["command"],
                  (try? JSONDecoder().decode(String.self, from: Data(type.utf8))) == "command",
                  let command = try? JSONDecoder().decode(String.self, from: Data(value.utf8)),
                  !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !command.contains("\0") else {
                if enabled { throw Invalid.status }
                return data
            }
            if command == silent {
                if enabled { return data }
                // Don't discard fields somebody added to our stand-alone line.
                guard line.keys.count == 2 else { throw Invalid.status }
                root["statusLine"] = nil
            } else {
                let replacement: String
                if command.hasPrefix(prefix), command.hasSuffix(suffix) {
                    if enabled { return data }
                    replacement = String(command.dropFirst(prefix.count).dropLast(suffix.count))
                } else {
                    // Another tool may have taken over. Never restore from
                    // a stale backup or wrap a partially edited Arrive filter.
                    guard !command.contains(filter) else { throw Invalid.status }
                    if !enabled { return data }
                    replacement = prefix + command + suffix
                }
                line["command"] = String(decoding: try JSONEncoder().encode(replacement), as: UTF8.self)
                root["statusLine"] = line.text
            }
        } else {
            if !enabled { return data }
            root["statusLine"] = try json(["type": "command", "command": silent])
        }
        let output = Data((root.text + "\n").utf8)
        guard output.count <= 2_097_152, (try? JSONSerialization.jsonObject(with: output)) != nil
        else { throw Invalid.status }
        return output
    }

    private static func command(_ provider: AgentProvider) -> String {
        tool + " agent-hook " + provider.rawValue + " >/dev/null 2>&1" + (provider.info.settings.reply.map { "; echo '\($0)'" } ?? " || :")
    }

    /// Nil if Arrive shares the file with others.
    static func ownFile(_ provider: AgentProvider) -> Data? {
        let info = provider.info, limit = info.settings.timeout, command = command(provider)
        let root: [String: Any]
        switch info.settings.format {
        case .plugin: return Data(OpenCodePlugin.source.utf8)
        case .copilotFile:
            let handler: [String: Any] = ["type": "command", "command": command, limit.key: limit.second]
            root = ["version": 1, "hooks": Dictionary(uniqueKeysWithValues: info.hooks.map { ($0.name, [handler]) })]
        case .kiroFile:
            root = ["version": "v1", "hooks": info.hooks.map { hook -> [String: Any] in
                ["name": "arrive-" + hook.name, "trigger": hook.name, limit.key: limit.second,
                 "action": ["type": "command", "command": command]]
            }]
        case .groups, .switchedGroups, .named, .topLevel, .flat, .toml: return nil
        }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }

    /// Also after somebody changed it, as long as it runs nothing but Arrive.
    static func isOwnFile(_ data: Data, _ provider: AgentProvider) -> Bool {
        if provider.info.settings.format == .plugin { return data.starts(with: Data(OpenCodePlugin.marker.utf8)) }
        func commands(_ value: Any) -> [String?] {
            if let list = value as? [Any] { return list.flatMap(commands) }
            guard let object = value as? [String: Any] else { return [] }
            return object.flatMap { key, value in
                ["command", "bash", "exec"].contains(key) ? [value as? String] : commands(value)
            }
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return false }
        let all = commands(root), ours = command(provider)
        return !all.isEmpty && all.allSatisfy { $0 == ours }
    }

    /// Kimi's file has everything else too, and nothing here can parse TOML.
    /// So only add whole sections at the end, where they are always valid, and
    /// remove only sections that run our command.
    private static func editToml(_ data: Data, provider: AgentProvider, adding: Bool) throws -> Data {
        let info = provider.info, command = command(provider)
        guard String(data: data, encoding: .utf8) != nil else { throw Invalid.toml(info.name) }
        let lines = data.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        func trimmed(_ line: String) -> String { line.trimmingCharacters(in: .whitespacesAndNewlines) }
        func bare(_ line: String) -> String { line.filter { !$0.isWhitespace && $0 != "\"" && $0 != "'" } }
        // Kimi may write our text back in the other kind of quotes.
        let basic = "\"" + command.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        func isOurs(_ line: String) -> Bool {
            let parts = line.split(separator: "=", maxSplits: 1).map { trimmed(String($0)) }
            return parts.count == 2 && parts[0] == "command" && (parts[1] == "'" + command + "'" || parts[1] == basic)
        }
        var rest = [String](), index = 0
        while index < lines.count {
            let next = lines[(index + 1)...].firstIndex { trimmed($0).hasPrefix("[") } ?? lines.count
            guard bare(lines[index]).hasPrefix("[[hooks]]"), lines[index..<next].contains(where: isOurs),
                  let last = lines[index..<next].lastIndex(where: { !trimmed($0).isEmpty && !trimmed($0).hasPrefix("#") }) else {
                rest.append(lines[index])
                index += 1
                continue
            }
            index = last + 1
            // One empty line belongs to each section.
            if let line = rest.last, trimmed(line).isEmpty { rest.removeLast() }
            else if index < lines.count - 1, trimmed(lines[index]).isEmpty { index += 1 }
        }
        var text = rest.joined(separator: "\n")
        guard !text.contains("agent-hook " + provider.rawValue) else { throw Invalid.toml(info.name) }
        if adding {
            let other = ["hooks=", "hooks.", "[hooks]", "[hooks.", "[[hooks."]
            guard !rest.contains(where: { line in other.contains { bare(line).hasPrefix($0) } }) else { throw Invalid.toml(info.name) }
            if !text.isEmpty, text.utf8.last != 10 { text += "\n" }
            let limit = info.settings.timeout
            text += info.hooks.map { "\n[[hooks]]\nevent = \"\($0.name)\"\ncommand = '\(command)'\n\(limit.key) = \(limit.second)\n" }.joined()
        }
        guard text.utf8.count <= 2_097_152 else { throw Invalid.toml(info.name) }
        return Data(text.utf8)
    }

    static func edit(_ data: Data, provider: AgentProvider, adding: Bool, answers: Bool = false) throws -> Data {
        if provider.info.settings.format == .toml { return try editToml(data, provider: provider, adding: adding) }
        // Foundation validates the document. Keep original values as text to
        // preserve key order, numbers, escapes and other people's hook groups.
        guard let text = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw Invalid.format }
        var root = try Object(text)
        // ZCode keeps its events one level down, behind a switch for them all.
        let file = provider.info.settings, switched = file.format == .switchedGroups, named = file.format == .named, flat = file.format == .flat
        let place = file.format == .topLevel ? nil : named ? "arrive" : "hooks"
        if adding, let off = file.offSwitch, root[off] == "true" { throw Invalid.off(provider.info.name) }
        var group = try place.map { try Object(root[$0] ?? "{}") } ?? root
        var hooks = switched ? try Object(group["events"] ?? "{}") : group
        // "exec" leaves no shell behind when Claude ends a waiting hook.
        let command = answers
            ? "if [ -x " + tool + " ]; then exec " + tool + " agent-ask " + provider.rawValue + " 2>/dev/null; fi"
            : self.command(provider)
        var changed = false
        if adding, switched && group["enabled"] != "true" || named && group["enabled"] == "false" {
            let handlers = try hooks.keys.filter { $0 != "enabled" }.flatMap { event -> [[String: Any]] in
                guard let groups = try JSONSerialization.jsonObject(with: Data((hooks[event] ?? "[]").utf8)) as? [[String: Any]]
                else { throw Invalid.format }
                return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? ($0["command"] == nil ? [] : [$0]) }
            }
            guard handlers.allSatisfy({ $0["command"] as? String == command }) else { throw Invalid.off(provider.info.name) }
            if named { hooks["enabled"] = nil } else { group["enabled"] = "true" }
            changed = true
        }
        for event in answers ? ["PermissionRequest"] : provider.info.hooks.map(\.name).sorted() {
            let raw = hooks[event] ?? "[]"
            guard let groups = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]
            else { throw Invalid.format }
            var sections = try split(raw, opening: "[", closing: "]")
            guard sections.count == groups.count else { throw Invalid.format }
            // A plain handler stands where others have a group of them.
            let plain = named && !event.hasSuffix("ToolUse") || flat
            var found = false
            for index in groups.indices.reversed() {
                guard let handlers = plain ? [groups[index]] : groups[index]["hooks"] as? [[String: Any]] else { throw Invalid.format }
                let keep = handlers.filter { handler in
                    !(handler["type"] as? String ?? "command" == "command" && handler["command"] as? String == command)
                }
                if keep.count == handlers.count { continue }
                found = true
                if adding { continue }
                if keep.isEmpty {
                    sections.remove(at: index)
                } else {
                    var section = try Object(sections[index])
                    section["hooks"] = try json(keep)
                    sections[index] = section.text
                }
                changed = true
            }
            if adding && !found {
                var handler: [String: Any] = ["command": command]
                if !flat { handler["type"] = "command" }
                handler[file.timeout.key] = file.timeout.second * (answers ? AgentHook.answerLimit + 10 : 1)
                if !answers, file.background, event != "Interrupt", event != "SessionEnd" { handler["async"] = true }
                sections.append(try json(plain ? handler : named ? ["matcher": "*", "hooks": [handler]] : ["hooks": [handler]]))
                changed = true
            } else if adding || !found { continue }
            hooks[event] = sections.isEmpty ? nil : "[" + sections.joined(separator: ", ") + "]"
        }
        guard changed else { return data }
        if switched {
            group["events"] = hooks.keys.isEmpty ? nil : hooks.text
            if group.keys == ["enabled"] { group["enabled"] = nil }
        } else {
            group = hooks
        }
        if flat, adding, root["version"] == nil { root["version"] = "1" }
        if let place { root[place] = group.keys.isEmpty ? nil : group.text } else { root = group }
        let output = Data((root.text + "\n").utf8)
        guard output.count <= 2_097_152, (try? JSONSerialization.jsonObject(with: output)) != nil
        else { throw Invalid.format }
        return output
    }

    private static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value,
            options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private struct Object {
        var keys: [String] = []
        var values: [String: String] = [:]
        var labels: [String: String] = [:]

        init(_ text: String) throws {
            for field in try split(text, opening: "{", closing: "}") {
                guard let separator = Self.separator(in: field)
                else { throw Invalid.format }
                let label = String(field[..<separator])
                let key = try JSONDecoder().decode(String.self, from: Data(label.utf8))
                guard values[key] == nil else { throw Invalid.format }
                keys.append(key)
                labels[key] = label
                values[key] = field[field.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        private static func separator(in field: String) -> String.Index? {
            var escaped = false, quoted = false
            let scalars = field.unicodeScalars
            for i in scalars.indices {
                if escaped { escaped = false }
                else if scalars[i] == "\\" { escaped = true }
                else if scalars[i] == "\"" { quoted.toggle() }
                else if !quoted && scalars[i] == ":" { return i }
            }
            return nil
        }

        subscript(key: String) -> String? {
            get { values[key] }
            set {
                if newValue == nil { keys.removeAll { $0 == key } }
                else if values[key] == nil { keys.append(key) }
                values[key] = newValue
            }
        }

        var text: String {
            let entries = keys.map { key in (labels[key] ?? "\"\(key)\"") + ": " + (values[key] ?? "") }
            return "{\n  " + entries.joined(separator: ",\n  ") + "\n}"
        }
    }

    /// Split only at commas in the outer container of already validated JSON.
    private static func split(_ source: String, opening: Character, closing: Character) throws -> [String] {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.first == opening, text.last == closing else { throw Invalid.format }
        var depth = 0, quoted = false, escaped = false
        var parts = [String]()
        var start = text.index(after: text.startIndex)
        let scalars = text.unicodeScalars
        for i in scalars.dropFirst().dropLast().indices {
            if escaped { escaped = false; continue }
            switch scalars[i] {
            case "\\" where quoted: escaped = true
            case "\"": quoted.toggle()
            case _ where quoted: continue
            case "[", "{": depth += 1
            case "]", "}": depth -= 1
            case "," where depth == 0:
                parts.append(String(text[start..<i]).trimmingCharacters(in: .whitespacesAndNewlines))
                start = text.index(after: i)
            default: break
            }
        }
        let last = text[start...].dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { parts.append(last) }
        return parts
    }
}
