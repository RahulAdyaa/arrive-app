import class AppKit.NSRunningApplication
import Darwin
import Foundation

/// Inspect only ancestors, never process arguments, other sessions or the
/// hook sender's claims about whom to watch or which terminal to activate.
struct AgentOrigin: Equatable {
    var owner: pid_t = 0
    var application: String?
    var applicationPID: pid_t?
    var tty: String?
    var conversation: String?
    private var desktopCandidate = true

    private static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2"]
    static let applications = terminals.union(AgentProvider.allCases.flatMap { $0.info.apps.map(\.id) })

    static func isTTY(_ tty: String) -> Bool {
        tty.hasPrefix("/dev/ttys") && tty.utf8.count == 12 && tty.utf8.suffix(3).allSatisfy { (48...57).contains($0) }
    }

    // Query the individual ancestor only. No NSApplication or window list is
    // required. A regular app can have no bundle ID and still be a valid target.
    private static func regularApp(_ pid: pid_t) -> String? {
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular, !app.isTerminated else { return nil }
        return app.bundleIdentifier ?? ""
    }

    mutating func inspect(_ pid: pid_t, path: String, provider: AgentProvider,
                          regularApp: (pid_t) -> String? = AgentOrigin.regularApp) {
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        // A bundled CLI run from Terminal still belongs to Terminal.
        let hadOwner = owner != 0
        if !hadOwner, provider.info.isProcess(name, path) { owner = pid }
        // Also support a CLI embedded in an unrecognised launcher. Its
        // regular ancestor is a focus target even if no owner was found.
        guard pid != owner, applicationPID == nil else { return }
        if let app = regularApp(pid) {
            applicationPID = pid
            // Only direct desktop sessions support exact thread links.
            // For other hosts send just their PID, never an app name or path.
            if Self.terminals.contains(app) ||
                (hadOwner && desktopCandidate && provider.info.apps.contains { $0.id == app }) {
                application = app
            }
        } else if hadOwner && (!path.contains(".app/Contents/") || (provider == .claude && name == "claude")) {
            // Started from a shell or by another Claude, not by the app itself.
            desktopCandidate = false
        }
    }

    /// Claude's app names its conversation only in the environment, and every
    /// program started below it inherits that. Trust it for the app's own
    /// direct child, never for a Claude in some terminal.
    mutating func readConversation(from environment: [String: String], provider: AgentProvider) {
        guard provider == .claude, application == AgentPacket.claudeApp, tty == nil,
              let id = environment["CLAUDE_CODE_HOST_SESSION_ID"], AgentPacket.isConversation(id) else { return }
        conversation = id
    }

    static func current(_ provider: AgentProvider) -> Self {
        var origin = Self()
        var pid = getppid()
        var buffer = [CChar](repeating: 0, count: 4096)
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        for _ in 0..<24 {
            guard pid > 1 else { break }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
                origin.inspect(pid, path: String(cString: buffer), provider: provider)
            }
            if origin.tty == nil, info.e_tdev != UInt32.max,
               devname_r(dev_t(bitPattern: info.e_tdev), S_IFCHR, &buffer, Int32(buffer.count)) != nil {
                let tty = "/dev/" + String(cString: buffer)
                if isTTY(tty) { origin.tty = tty }
            }
            guard origin.applicationPID == nil, let parent = Int32(exactly: info.pbi_ppid) else { break }
            pid = parent
        }
        origin.readConversation(from: ProcessInfo.processInfo.environment, provider: provider)
        return origin
    }
}

public enum AgentHook {
    public static func limit(_ provider: AgentProvider?) -> Int { provider?.info.limit ?? 150 }

    /// Best effort, one way only. The CLI also has an independent process
    /// deadline so a blocked read or filesystem stall cannot block an agent.
    public static func submit(_ provider: AgentProvider) {
        let deadline = LocalSocket.now + Double(limit(provider) - 30) / 1000
        let destination = try? receiver()
        // Even a silent exit 0 breaks the agent's writer if it still has a
        // large tool result to send. Drain to EOF under the CLI's 150 ms
        // watchdog, discarding unavailable or oversized input as it arrives.
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var data: Data? = destination == nil ? nil : Data()
        while true {
            let count = read(STDIN_FILENO, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return }
            if count == 0 { break }
            if let size = data?.count, size + count > 1_048_576 { data = nil }
            data?.append(bytes, count: count)
        }
        guard let (paths, token) = destination, let data, LocalSocket.now < deadline,
              let packet = AgentPacket.extract(data, provider: provider, origin: .current(provider)) else { return }
        do {
            let frame = try AgentWire.encode(packet, token: token)
            try AgentWire.send(frame, paths: paths, before: deadline)
        } catch {
            // Deliberately silent even on malformed input or disconnection.
        }
    }

    static func receiver() throws -> (HubPaths, String)? {
        let paths = try HubPaths(createDirectory: false)
        guard try paths.socketIdentity(at: paths.agentSocketPath) != nil else { return nil }
        return (paths, try paths.agentToken())
    }
}
