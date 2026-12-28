import Darwin
import Foundation

enum Ancestors {
    /// From a process up to the ones that started it, until `visit` says stop.
    /// Never reads what a process was started with.
    static func walk(from first: pid_t, visit: (_ pid: pid_t, _ path: String?, _ tty: String?) -> Bool) {
        var pid = first
        var buffer = [CChar](repeating: 0, count: 4096)
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        for _ in 0..<24 {
            guard pid > 1 else { return }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return }
            let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
            var tty: String?
            if info.e_tdev != UInt32.max,
               devname_r(dev_t(bitPattern: info.e_tdev), S_IFCHR, &buffer, Int32(buffer.count)) != nil {
                let name = "/dev/" + String(cString: buffer)
                if AgentOrigin.isTTY(name) { tty = name }
            }
            guard visit(pid, path, tty), let parent = Int32(exactly: info.pbi_ppid) else { return }
            pid = parent
        }
    }
}

/// The app that a job runs in, and its tab in a terminal. Found from the
/// process at the other end of the socket, never from what it says.
public struct JobOrigin: Equatable, Sendable {
    public let pid: pid_t
    public let tty: String?

    public init(pid: pid_t, tty: String? = nil) {
        self.pid = pid
        self.tty = tty
    }

    /// Nil without an app above it, as in tmux or over ssh.
    static func of(_ process: pid_t, regularApp: (pid_t) -> String? = AgentOrigin.regularApp) -> Self? {
        var tab: String?, app: pid_t?
        Ancestors.walk(from: process) { pid, _, tty in
            if tab == nil { tab = tty }
            if regularApp(pid) != nil { app = pid }
            return app == nil
        }
        return app.map { Self(pid: $0, tty: tab) }
    }
}
