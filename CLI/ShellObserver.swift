import Darwin
import Foundation
import HubCore

/// A private pipe from an interactive shell conveys exactly one prompt status.
/// EOF, suspension and a dead parent are not evidence of a completed job.
func observeShell(parent: pid_t, title: String, signature: String?) {
    let tracker = Reporter(executable: title, source: .zsh, signature: signature)
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    var announced = false
    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)

    while getppid() == parent {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        let timeout = announced ? 1_000 : Int32(min(1_000, max(0, remaining * 1_000)).rounded(.up))
        let ready = poll(&input, 1, timeout)
        if ready < 0 && errno == EINTR { continue }
        guard ready >= 0, getppid() == parent else { return }
        if ready == 0 {
            if !announced && ProcessInfo.processInfo.systemUptime >= deadline {
                announced = true
                tracker.start { getppid() == parent }
            }
            continue
        }

        var code: UInt8 = 0
        guard read(STDIN_FILENO, &code, 1) == 1, announced else { return }
        switch code {
        case 0x53: tracker.finish(.succeeded) // S
        case 0x46: tracker.finish(.failed)    // F
        case 0x43: tracker.finish(.cancelled) // C
        default: break
        }
        return
    }
}
