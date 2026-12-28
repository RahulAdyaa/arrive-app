import CryptoKit
import Darwin
import Foundation
import HubCore

/// Private, short-lived handoff from a bundled reporter. The protocol still
/// carries a fresh UUID per run, with no stable identifier or working directory.
public final class RunContext {
    private let name: String
    private let paths: HubPaths
    private var file: FileHandle?

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func digest(command: String, arguments: [String] = [], directory: String) -> String {
        projectKey(signature: signature(command: command, arguments: arguments), directory: directory)
    }

    private static func projectKey(signature: String, directory: String) -> String {
        hash(signature + "\0" + directory)
    }

    /// Use known task-oriented tools only. Arbitrary positional operands may
    /// be filenames, credentials or shell programs even if they look like words.
    /// Keep the zsh selector in sync, including NUL-separated field boundaries.
    public static func signature(command: String, arguments: [String]) -> String {
        var name = (command as NSString).lastPathComponent
        var words = arguments.prefix(16)
        let bare = hash(name)
        while ["sudo", "env", "time", "nice", "npx", "bunx"].contains(name) {
            while let word = words.first, word.hasPrefix("-") || (name == "env" && word.contains("=")) {
                words.removeFirst()
                if word == "--" { break }
                if ["-u", "-g", "-h", "-C", "-o", "-f", "--user", "--group",
                    "--package", "--prefix", "--chdir", "--unset", "--adjustment"].contains(word)
                    || (word == "-p" && ["sudo", "npx", "bunx"].contains(name))
                    || (name == "nice" && word == "-n") {
                    guard !words.isEmpty else { return bare }
                    words.removeFirst()
                }
            }
            guard let tool = words.popFirst(), !tool.contains(":"), !tool.contains("@") else { return bare }
            name = (tool as NSString).lastPathComponent
        }
        if name.range(of: #"^(python|pypy)([23](\.[0-9]+)?)?$"#, options: .regularExpression) != nil {
            while let flag = words.first, ["-u", "-B", "-O", "-OO", "-q", "-I"].contains(flag) {
                words.removeFirst()
            }
            guard words.popFirst() == "-m", let module = words.popFirst(), module.utf8.count <= 64,
                  module.range(of: #"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*\z"#,
                               options: .regularExpression) != nil else { return hash(name) }
            name = module
        }
        let tools = ["npm", "pnpm", "yarn", "bun", "deno", "make", "gmake", "git", "swift",
                     "cargo", "go", "docker", "podman", "brew", "pip", "pip3", "uv", "gradle",
                     "mvn", "rails", "vite", "bazel", "just", "task", "gh", "kubectl"]
        guard tools.contains(name) else { return hash(name) }
        if name == "git" {
            while words.first == "-C" || words.first == "-c" { words = words.dropFirst(2) }
        }
        while let flag = words.first, flag.hasPrefix("-") {
            // Never mistake the value of an unknown option for a subcommand.
            guard ["-v", "-q", "--silent", "--quiet", "--verbose", "--release", "-s", "-j"].contains(flag)
                || flag.contains("=") || flag.range(of: #"^-j[0-9]+$"#, options: .regularExpression) != nil
            else { return hash(name) }
            words.removeFirst()
            if flag == "-j", words.first?.allSatisfy(\.isNumber) == true { words.removeFirst() }
        }
        var fields = [name]
        for word in words.prefix(2) {
            guard word.utf8.count <= 32,
                  word.range(of: #"^[A-Za-z][A-Za-z0-9_-]*\z"#, options: .regularExpression) != nil else { break }
            fields.append(word)
            if !["make", "gmake", "gradle", "mvn"].contains(name),
               !["run", "run-script", "exec", "compose", "package", "tool", "workspace",
                 "remote", "submodule", "pr", "repo", "workflow"].contains(word) { break }
        }
        return hash(fields.joined(separator: "\0"))
    }

    private static func filename(for key: ActivityKey) -> String? {
        guard TerminalSource(rawValue: key.source) != nil,
              UUID(uuidString: key.id)?.uuidString.lowercased() == key.id else { return nil }
        return "runcontext-\(key.source)-\(key.id)"
    }

    public init?(key: ActivityKey, command: String, signature: String? = nil, directory: String, paths: HubPaths) {
        guard let name = Self.filename(for: key), !command.isEmpty, directory.first == "/",
              (try? paths.checkDirectory()) != nil else { return nil }
        let signature = signature ?? Self.signature(command: command, arguments: [])
        guard signature.utf8.count == 64, signature.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        self.name = name
        self.paths = paths
        // Acquire the lease at creation so a concurrent prune cannot mistake
        // a new file for an orphan. No lock wait on the reporting queue.
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
        let fd = open(paths.directory.appendingPathComponent(name).path, flags, 0o600)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        file = handle
        let hash = Self.projectKey(signature: signature, directory: directory)
        do { try handle.write(contentsOf: Data(hash.utf8)) }
        catch { close(); return nil }
    }

    deinit { close() }

    public func close() {
        guard let file else { return }
        Self.remove(file, name: name, paths: paths)
        try? file.close()
        self.file = nil
    }

    /// A detached file left by a crashed reporter is never a live context.
    public static func read(for key: ActivityKey, paths: HubPaths) -> String? {
        guard let name = filename(for: key),
              let file = try? paths.privateFile(paths.directory.appendingPathComponent(name).path),
              flock(file.fileDescriptor, LOCK_SH | LOCK_NB) == -1, errno == EWOULDBLOCK,
              let data = try? file.read(upToCount: 65), data.count == 64,
              data.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func prune(paths: HubPaths) {
        guard (try? paths.checkDirectory()) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.directory.path)
        else { return }
        for name in names where name.hasPrefix("runcontext-") {
            let parts = name.split(separator: "-", maxSplits: 2)
            guard parts.count == 3,
                  filename(for: ActivityKey(source: String(parts[1]), id: String(parts[2]))) == name,
                  let file = try? paths.privateFile(paths.directory.appendingPathComponent(name).path),
                  flock(file.fileDescriptor, LOCK_SH | LOCK_NB) == 0 else { continue }
            remove(file, name: name, paths: paths)
        }
    }

    /// Remove only the inode we opened, even if a name was replaced mid-run.
    private static func remove(_ file: FileHandle, name: String, paths: HubPaths) {
        let directory = open(paths.directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { return }
        defer { Darwin.close(directory) }
        var held = stat(), current = stat()
        guard fstat(file.fileDescriptor, &held) == 0,
              fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else { return }
        unlinkat(directory, name, 0)
    }
}
