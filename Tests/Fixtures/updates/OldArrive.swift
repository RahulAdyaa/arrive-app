import AppKit

// A made-up Arrive for Tests/update_smoke.py. It takes the lock and opens the
// socket, and starts its own get.sh the way a click on Update does. Files in
// the test's folder tell it what to do. "Updates" is cut out of App/Updates.swift.
let app = Bundle.main.bundleURL
let name = app.deletingPathExtension().lastPathComponent
let ours = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as! String
let root = URL(fileURLWithPath: Bundle.main.object(forInfoDictionaryKey: "TestFolder") as! String)
let home = root.appendingPathComponent("home")
let data = home.appendingPathComponent("Library/Application Support/" + name)

func note(_ text: String) {
    let file = open(root.path + "/events", O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
    let line = "\(ours) \(text)\n"
    write(file, line, line.utf8.count)
    close(file)
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if FileManager.default.fileExists(atPath: root.path + "/crash-" + ours) { note("crashes"); exit(1) }
        let lock = open(data.path + "/hub.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { note("can't take the lock"); return }
        chdir(data.path) // The whole path is too long for a socket.
        unlink("hub.sock")
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = fcntl(sock, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array("hub.sock".utf8)) }
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        listen(sock, 1)
        note("opens")
        wait()
    }

    func wait() {
        let press = root.appendingPathComponent("press")
        guard FileManager.default.fileExists(atPath: press.path) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.wait() }
            return
        }
        try? FileManager.default.removeItem(at: press)
        setenv("HOME", home.path, 1)
        setenv("TMPDIR", root.path, 1)
        setenv("PATH", root.path + "/bin:/usr/bin:/bin:/usr/sbin:/sbin", 1)
        let script = Bundle.main.url(forResource: "get", withExtension: "sh")!.path
        let pid = try! Updates.spawn(["/bin/bash", script], log: data.appendingPathComponent("update.log"))
        Thread.detachNewThread { let code = Updates.wait(pid); note("hears \(code)") }
    }

    // Like the real one.
    func applicationWillTerminate(_ notification: Notification) { unlink("hub.sock") }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard FileManager.default.fileExists(atPath: root.path + "/stubborn") else { note("quits"); return .terminateNow }
        note("stays open")
        return .terminateCancel
    }
}

MainActor.assumeIsolated {
    let delegate = Delegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
