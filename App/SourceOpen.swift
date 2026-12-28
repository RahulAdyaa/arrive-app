import AppKit
import ArriveIPC
import Darwin
import HubCore

/// A running app that something on the notch comes from.
struct SourceApp: Equatable, Sendable {
    let pid: pid_t
    let name: String
    var bundle: String?
    /// Its tab, for a command in a terminal.
    var tty: String?
    /// When it was seen. A later process may have been given the same number.
    var seen = Date()

    /// Only apps with windows. Nil for a program that is gone already.
    @MainActor static func of(_ pid: pid_t, tty: String? = nil) -> Self? {
        guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular, !app.isTerminated,
              let name = app.localizedName else { return nil }
        return Self(pid: pid, name: name, bundle: app.bundleIdentifier, tty: tty)
    }
}

/// Where a click on the notch leads. Nil where only Arrive itself has more.
enum SourcePlace: Equatable {
    case app(SourceApp)
    /// The first running one of these.
    case running(bundle: String, name: String)
    case file(URL)
    /// A file that only the browser's own helper can show.
    case reveal
    case page(URL)

    /// For VoiceOver and the help tag.
    var label: String {
        switch self {
        case .app(let app): "Open \(app.name)"
        case .running(_, let name): "Open \(name)"
        case .file, .reveal: "Show in Finder"
        case .page: "Open the run on GitHub"
        }
    }
}

/// Opens what is already there. It never starts an app that has quit, never
/// makes a second copy, and tells no app to do anything but come forward.
@MainActor
enum SourceOpen {
    static func open(_ place: SourcePlace) -> Bool {
        switch place {
        case .app(let source):
            guard let app = NSRunningApplication(processIdentifier: source.pid), matches(source, app.bundleIdentifier, app.launchDate),
                  front(app) else { return false }
            if let bundle = source.bundle { AgentOpen.selectTab(application: bundle, tty: source.tty) }
            return true
        case .running(let bundle, _):
            return NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first.map(front) ?? false
        case .file(let file):
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([file])
            return true
        case .reveal: return false
        case .page(let page): return NSWorkspace.shared.open(page)
        }
    }

    nonisolated static func matches(_ source: SourceApp, _ bundle: String?, _ launched: Date?) -> Bool {
        source.pid > 1 && bundle == source.bundle && launched.map { $0 <= source.seen } ?? true
    }

    /// What a click in the Dock does. Only activating an app leaves its window
    /// in the Dock, and macOS may ignore that from an app that isn't in front.
    static func front(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        if app.isHidden { app.unhide() }
        // The address can't say which of two running copies is meant.
        let copies = app.bundleIdentifier.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).count } ?? 1
        guard copies < 2, let place = app.bundleURL, place.pathExtension == "app" else { return app.isActive || app.activate() }
        let how = NSWorkspace.OpenConfiguration()
        how.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: place, configuration: how) { _, error in
            if error != nil { DispatchQueue.main.async { app.activate() } }
        }
        return true
    }
}

/// Which app is writing a file. macOS says that a file is being downloaded,
/// but not by whom.
enum FileHolder {
    /// Asks only about the given processes, and only whether they have this
    /// file open. That takes a few milliseconds, asking about all takes 140.
    static func pid(of file: URL, among candidates: [pid_t]) -> pid_t? {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return nil }
        return candidates.first { has($0, device: UInt32(bitPattern: info.st_dev), inode: info.st_ino) }
    }

    private static func has(_ pid: pid_t, device: UInt32, inode: UInt64) -> Bool {
        let each = MemoryLayout<proc_fdinfo>.stride
        let need = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard need > 0 else { return false }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(need) / each + 16)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * each))
        guard size > 0 else { return false }
        return files.prefix(Int(size) / each).contains { entry in
            guard entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return false }
            var node = vnode_fdinfo()
            let length = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEINFO, &node, length) == length else { return false }
            return node.pvi.vi_stat.vst_ino == inode && node.pvi.vi_stat.vst_dev == device
        }
    }

    /// Safari writes from a helper that belongs to all apps with web views.
    /// But nobody else makes a "Name.download" folder.
    static func isSafaris(_ file: URL) -> Bool {
        file.pathExtension == "download" || file.deletingLastPathComponent().pathExtension == "download"
    }

    @MainActor static func browser(of file: URL) async -> SourceApp? {
        if isSafaris(file) {
            return NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first
                .flatMap { SourceApp.of($0.processIdentifier) }
        }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier)
        return await Task.detached(priority: .utility) { pid(of: file, among: apps) }.value.flatMap { SourceApp.of($0) }
    }
}
