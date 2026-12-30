import Darwin
import Foundation

/// Lets the Update button of 0.1.1 and 0.1.2 work.
///
/// The script in those two doesn't see the Arrive that started it, so it never
/// quits it, and then the new one can't start. Nobody can change that script
/// any more. But after it has checked the download, and right before it swaps
/// the apps, it runs `arrivectl --help` of the new version to see if it runs
/// on this Mac. Only there, this asks the old Arrive to quit.
///
/// Remove this when nobody has 0.1.1 or 0.1.2 any more.
enum OldUpdate {
    private static let versions: Set = ["0.1.1", "0.1.2"]

    /// False if the old Arrive stays open. The script then stops and changes nothing.
    static func makeRoom() -> Bool {
        guard let new = path(of: getpid()).flatMap(download), let id = info(new, "CFBundleIdentifier"),
              let program = info(new, "CFBundleExecutable"), let (pid, old) = opener(id, program) else { return true }
        reopen(old, program, after: getppid())
        // As the script does it, like ⌘Q and never by force.
        let ask = Process()
        ask.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        ask.arguments = ["-l", "JavaScript", "-e", """
            ObjC.import('AppKit'); const a = $.NSRunningApplication.runningApplicationWithProcessIdentifier(\(pid)); a.isNil() ? '' : a.terminate
            """]
        ask.standardOutput = FileHandle.nullDevice
        ask.standardError = FileHandle.nullDevice
        guard (try? ask.run()) != nil else { return false }
        for _ in 0..<50 {
            if kill(pid, 0) != 0 { return true }
            usleep(200_000)
        }
        return false
    }

    /// The app around this program, if it is a download that the script has just unpacked.
    private static func download(_ program: String) -> URL? {
        let app = URL(fileURLWithPath: program).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = app.deletingLastPathComponent()
        guard app.pathExtension == "app", folder.lastPathComponent == "app",
              folder.deletingLastPathComponent().lastPathComponent.hasPrefix("arrive.") else { return nil }
        return app
    }

    /// The installed old Arrive that started the script that started this.
    private static func opener(_ id: String, _ program: String) -> (pid_t, URL)? {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let places = ["/Applications", home + "/Applications"].compactMap(real)
        var pid = getppid()
        for _ in 0..<8 where pid > 1 {
            var about = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &about, size) == size, about.pbi_uid == getuid() else { return nil }
            for place in places {
                let app = URL(fileURLWithPath: place).appendingPathComponent(program + ".app")
                if path(of: pid) == app.path + "/Contents/MacOS/" + program, info(app, "CFBundleIdentifier") == id,
                   let version = info(app, "CFBundleShortVersionString"), versions.contains(version) { return (pid, app) }
            }
            pid = pid_t(about.pbi_ppid)
        }
        return nil
    }

    /// The script doesn't know that Arrive was open. If it fails after this,
    /// it puts the old app back but doesn't open it, so somebody has to.
    private static func reopen(_ app: URL, _ program: String, after script: pid_t) {
        var files: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&files)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&files); posix_spawnattr_destroy(&attributes) }
        for file in 0...2 as ClosedRange<Int32> { posix_spawn_file_actions_addopen(&files, file, "/dev/null", O_RDWR, 0) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let wait = #"while kill -0 "$1"; do sleep 1; done; pgrep -U "$(id -u)" -x "$2" || open "$3""#
        let arguments: [String] = ["/bin/sh", "-c", wait, "sh", String(script), program, app.path]
        var words: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        var pid: pid_t = 0
        posix_spawn(&pid, "/bin/sh", &files, &attributes, &words, environ)
    }

    private static func info(_ app: URL, _ key: String) -> String? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return list[key] as? String
    }

    private static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return real(String(cString: buffer))
    }

    private static func real(_ path: String) -> String? {
        guard let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        return String(cString: found)
    }
}
