import Darwin
import Foundation

enum AgentMonitor {
    struct Owner: Equatable, Sendable {
        let pid: Int32
        let birth: UInt64
    }

    /// Never take an executable path from a hook. Check for PID reuse on
    /// either side of the kernel lookup, using the same UID as the tracker.
    static func executable(_ owner: Owner) -> String? {
        guard birth(owner.pid) == owner.birth else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(owner.pid, &path, UInt32(path.count)) > 0,
              birth(owner.pid) == owner.birth else { return nil }
        return String(cString: path)
    }

    static func birth(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_status != SZOMB else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    static func children(_ pid: Int32) -> Set<Int32>? {
        var pids = [Int32](repeating: 0, count: 128)
        let count = pids.withUnsafeMutableBytes {
            proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
        }
        guard count >= 0, pids.last == 0 else { return nil }
        return Set(pids.filter { $0 > 1 })
    }
}

struct ClaudeStatus: Decodable, Sendable {
    let sessionId: String
    let status: String
    let waitingFor: String?

    static func parse(_ data: Data) -> [String: ClaudeStatus]? {
        guard let entries = try? JSONDecoder().decode([ClaudeStatus].self, from: data) else { return nil }
        return Dictionary(entries.map { ($0.sessionId, $0) }, uniquingKeysWith: { _, last in last })
    }

    static func executable(owners: [AgentMonitor.Owner],
                           resolve: (AgentMonitor.Owner) -> String? = AgentMonitor.executable,
                           available: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        let installed = [NSHomeDirectory() + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        if let path = installed.first(where: available) { return path }
        for owner in owners {
            guard let path = resolve(owner), path.hasPrefix("/"), available(path) else { continue }
            // Match the native executable and Claude's versioned installation.
            // A launcher, shell or unrelated process is never a listing tool.
            if path.hasSuffix("/claude") ||
                path.range(of: #"/claude/versions/\d+\.\d+\.\d+([.-][a-zA-Z0-9.-]+)?$"#,
                           options: .regularExpression) != nil { return path }
        }
        return nil
    }

    /// No shell, stdin, logs, temp files or inherited project directory. Bound
    /// the whole listing, including a stuck writer or inherited pipe.
    static func list(owners: [AgentMonitor.Owner]) -> [String: ClaudeStatus]? {
        guard let path = executable(owners: owners) else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = ["agents", "--json"]
        process.environment = ["HOME": NSHomeDirectory(), "DISABLE_AUTOUPDATER": "1",
                               "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
                               "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? pipe.fileHandleForReading.close()
        }
        var fd = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data(), bytes = [UInt8](repeating: 0, count: 16384)
        while data.count < 1_048_576 {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0, poll(&fd, 1, Int32(left * 1000)) > 0 else { return nil }
            let n = bytes.withUnsafeMutableBytes { read(fd.fd, $0.baseAddress, $0.count) }
            guard n >= 0 else { return nil }
            if n == 0 {
                while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                guard !process.isRunning, process.terminationStatus == 0 else { return nil }
                return parse(data)
            }
            data.append(contentsOf: bytes.prefix(n))
        }
        return nil
    }
}
