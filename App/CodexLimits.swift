import ArriveIPC
import Darwin
import Foundation

/// One short-lived stdio session. Codex itself owns authentication. Never
/// inherit a project directory, executable search path or API key.
enum CodexLimits {
    static func read() async -> UsageSnapshot? {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ARRIVE_HOME"] == nil, environment["ARRIVE_DEFAULTS_SUITE"] == nil,
              !Task.isCancelled else { return nil }
        let home = NSHomeDirectory()
        guard let path = paths(home: home).first(where: { path in
            var info = stat()
            return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
                info.st_mode & 0o022 == 0 && (info.st_uid == getuid() || info.st_uid == 0) &&
                access(path, X_OK) == 0
        }) else { return nil }
        return await read(executable: URL(fileURLWithPath: path), home: home, timeout: 5)
    }

    static func paths(home: String) -> [String] {
        let bundled = "/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let endings: [String] = ["/ChatGPT.app" + bundled, "/Codex.app" + bundled, "/Codex.app/Contents/Resources/codex"]
        // In steps with types: Xcode 26.3 gives up on one long expression.
        let folders: [String] = ["/Applications", home + "/Applications"]
        let apps: [String] = folders.flatMap { folder in endings.map { folder + $0 } }
        let commands: [String] = AgentFinder.own(URL(fileURLWithPath: home)) + AgentFinder.shared
        return apps + commands.map { $0 + "/codex" }
    }

    static func read(executable: URL, home: String, timeout: TimeInterval) async -> UsageSnapshot? {
        let worker = Task.detached(priority: .utility) {
            exchange(executable: executable, home: home, timeout: timeout)
        }
        return await withTaskCancellationHandler {
            let snapshot = await worker.value
            return Task.isCancelled ? nil : snapshot
        } onCancel: {
            worker.cancel()
        }
    }

    private static func exchange(executable: URL, home: String, timeout: TimeInterval) -> UsageSnapshot? {
        guard !Task.isCancelled else { return nil }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = ["app-server", "--listen", "stdio://"]
        // From npm it is a script, and its Node is beside it.
        process.environment = ["HOME": home, "PATH": executable.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        do { try process.run() } catch { return nil }
        defer {
            try? writer.close()
            // A hung server, including one whose stdout was inherited by
            // another process, must not outlive the request indefinitely.
            for _ in 0..<20 {
                if !process.isRunning || Task.isCancelled { break }
                usleep(5_000)
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? reader.close()
        }
        func send(_ message: String) -> Bool {
            let data = Data((message + "\n").utf8)
            return data.withUnsafeBytes { Darwin.write(writer.fileDescriptor, $0.baseAddress, $0.count) == $0.count }
        }
        guard send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"arrive","title":"Arrive","version":"1.0"}}}"#) else { return nil }
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 8192), line = Data()
        var remaining = 262_144, expected = 1
        while !Task.isCancelled && remaining > 0 && ProcessInfo.processInfo.systemUptime < deadline {
            let ready = poll(&fd, 1, 40)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return nil }
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd.fd, $0.baseAddress, min($0.count, remaining)) }
            guard count > 0 else { return nil }
            remaining -= count
            for byte in bytes.prefix(count) {
                if byte != 10 { line.append(byte); continue }
                guard !Task.isCancelled, let reply = try? JSONDecoder().decode(Reply.self, from: line) else { return nil }
                line.removeAll(keepingCapacity: true)
                if reply.method != nil && reply.id == nil { continue }
                guard reply.method == nil, reply.id == expected, let result = reply.result else { return nil }
                if expected == 2 { return result.snapshot(at: Date()) }
                guard send(#"{"method":"initialized","params":{}}"#),
                      send(#"{"id":2,"method":"account/rateLimits/read"}"#) else { return nil }
                expected = 2
            }
        }
        return nil
    }

    private struct Reply: Decodable {
        let id: Int?
        let method: String?
        let result: Limits?
    }

    // https://learn.chatgpt.com/docs/app-server#account-and-authentication
    // Only the Codex bucket is meaningful. Never pick the first model,
    // account details, credits or a window based on its array position.
    struct Limits: Decodable {
        private struct Buckets: Decodable { let codex: Bucket? }
        private struct Bucket: Decodable {
            let limitId: String?
            let primary, secondary: Window?
        }
        private struct Window: Decodable {
            let usedPercent: Double?
            let resetsAt, windowDurationMins: Int?
        }
        private let rateLimitsByLimitId: Buckets?
        private let rateLimits: Bucket?

        func snapshot(at now: Date) -> UsageSnapshot? {
            let candidate = rateLimitsByLimitId.map(\.codex) ?? rateLimits
            guard let bucket = candidate, bucket.limitId == nil || bucket.limitId == "codex" else { return nil }
            func window(minutes: Int) -> UsageWindow? {
                let matches = [bucket.primary, bucket.secondary].compactMap { $0 }
                    .filter { $0.windowDurationMins == minutes }
                guard matches.count == 1, let value = matches.first?.usedPercent,
                      let timestamp = matches.first?.resetsAt else { return nil }
                let reset = Date(timeIntervalSince1970: TimeInterval(timestamp))
                guard reset > now, reset.timeIntervalSince(now) <= Double(minutes * 60 + 60) else { return nil }
                return UsageWindow(usedPercent: value, resetsAt: reset)
            }
            return UsageSnapshot(fiveHour: window(minutes: 300), weekly: window(minutes: 10_080))
        }
    }
}
