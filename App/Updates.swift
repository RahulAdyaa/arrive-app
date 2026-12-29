import AppKit
import Darwin
import HubCore
import SwiftUI

/// Three numbers, as in a release's tag "v0.1.1".
struct AppVersion: Comparable, Equatable, CustomStringConvertible {
    let numbers: [Int]
    var description: String { numbers.map(String.init).joined(separator: ".") }

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ (1...6).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        numbers = parts.compactMap { Int($0) }
    }

    /// The page of the newest release answers with the address of its tag.
    init?(release address: String) {
        let start = Updates.repository + "/releases/tag/v"
        guard address.hasPrefix(start) else { return nil }
        self.init(String(address.dropFirst(start.count)))
    }

    static func < (a: AppVersion, b: AppVersion) -> Bool { a.numbers.lexicographicallyPrecedes(b.numbers) }
}

/// Asks GitHub once a day for the newest version, and installs it after a
/// click with the same script as the line for Terminal. That script comes with
/// the app, never from the network. It checks the download, swaps the app,
/// starts it, and brings the old one back if the new one doesn't start.
@MainActor
final class Updates: ObservableObject {
    enum State: Equatable {
        case none, ready(AppVersion), installing(AppVersion), failed(AppVersion)
    }

    /// Replaced in tests, which never go online or install anything.
    struct Tools {
        var latest: () async throws -> AppVersion
        /// Calls back only if this Arrive is still open when the script ends.
        var install: (URL, @escaping @MainActor @Sendable (Int32) -> Void) throws -> Void

        static let real = Tools(latest: { try await Updates.askGitHub() }, install: { log, done in
            guard let script = Bundle.main.url(forResource: "get", withExtension: "sh") else { throw CocoaError(.fileNoSuchFile) }
            let pid = try Updates.spawn(["/bin/bash", script.path], log: log)
            Thread.detachNewThread {
                let code = Updates.wait(pid)
                Task { @MainActor in done(code) }
            }
        })
    }

    nonisolated static let repository = "https://github.com/RahulAdyaa/arrive-app"
    static let day: TimeInterval = 24 * 3600

    @Published private(set) var state = State.none { didSet { if state != oldValue { onChange?() } } }
    // The menu that shows these is drawn again only after onChange.
    @Published private(set) var isOn: Bool { didSet { onChange?() } }
    @Published private(set) var checking = false { didSet { onChange?() } }
    /// Nil in a copy that the script wouldn't replace, such as a test build.
    @Published private(set) var current: AppVersion?
    var onChange: (() -> Void)?
    var onNews: ((AppVersion) -> Void)?
    var onNotice: ((String) -> Void)?

    private let defaults: UserDefaults
    private let tools: Tools
    private let now: () -> Date
    private var log: URL?
    private var loop: Task<Void, Never>?

    var isInstalling: Bool { if case .installing = state { true } else { false } }

    init(defaults: UserDefaults, tools: Tools = .real, now: @escaping () -> Date = { .now }) {
        self.defaults = defaults
        self.tools = tools
        self.now = now
        isOn = defaults.object(forKey: "checkForUpdates") as? Bool ?? true
    }

    /// Where the script installs. Any other copy is left alone.
    nonisolated static func isInstalled(_ app: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                        profile: String? = ProcessInfo.processInfo.environment["ARRIVE_HOME"]) -> Bool {
        profile == nil && [home.path + "/Applications/Arrive.app", "/Applications/Arrive.app"].contains(app.path)
    }

    static var bundled: AppVersion? {
        guard isInstalled(Bundle.main.bundleURL), Bundle.main.url(forResource: "get", withExtension: "sh") != nil else { return nil }
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap { AppVersion($0) }
    }

    /// Returns what to say about an update that was started before this launch.
    @discardableResult func start(_ version: AppVersion?, folder: URL) -> String? {
        guard let version else { return nil }
        current = version
        log = folder.appendingPathComponent("update.log")
        if let known = saved("updateReady") {
            if known > version { state = .ready(known) } else { defaults.removeObject(forKey: "updateReady") }
        }
        let wanted = saved("updatingTo")
        defaults.removeObject(forKey: "updatingTo")
        run()
        return wanted.map { version >= $0 ? "Arrive is up to date. This is \(version)." : "The update didn’t start, so Arrive \(version) is back." }
    }

    private func saved(_ key: String) -> AppVersion? { defaults.string(forKey: key).flatMap { AppVersion($0) } }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func toggle() {
        isOn.toggle()
        defaults.set(isOn, forKey: "checkForUpdates")
        run()
    }

    /// Seconds until the next question. A clock that was set back asks now.
    var wait: TimeInterval {
        guard let last = defaults.object(forKey: "updateCheck") as? Date, last <= now() else { return 0 }
        return max(0, Self.day - now().timeIntervalSince(last))
    }

    private func run() {
        stop()
        guard isOn, current != nil else { return }
        loop = Task { [weak self] in
            // Starting comes first, and a Mac that wakes up isn't online at once.
            var pause: TimeInterval = 30
            while !Task.isCancelled {
                pause = max(pause, self?.wait ?? 0)
                do { try await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause / 10)) } catch { return }
                guard let self else { return }
                pause = await self.check() ? 30 : 3600
            }
        }
    }

    /// False if GitHub didn't answer. Only a person who asked hears about that.
    @discardableResult func check(asked: Bool = false) async -> Bool {
        guard let current, !checking, !isInstalling else { return true }
        checking = true
        defer { checking = false }
        guard let latest = try? await tools.latest() else {
            if asked, !isInstalling { onNotice?("Couldn’t ask GitHub for a new version. Try again later.") }
            return false
        }
        defaults.set(now(), forKey: "updateCheck")
        // Update was clicked while GitHub was answering.
        guard !isInstalling else { return true }
        guard latest > current else {
            state = .none
            defaults.removeObject(forKey: "updateReady")
            if asked { onNotice?("Arrive is up to date. This is \(current).") }
            return true
        }
        state = .ready(latest)
        defaults.set(latest.description, forKey: "updateReady")
        // Once for each version. After that, only the line in the panel stays.
        if !asked, saved("updateNews") != latest { onNews?(latest) }
        defaults.set(latest.description, forKey: "updateNews")
        return true
    }

    func install() {
        let version: AppVersion
        switch state {
        case .ready(let next), .failed(let next): version = next
        case .none, .installing: return
        }
        guard let log else { return }
        state = .installing(version)
        // The new Arrive reads this. This one is closed by then.
        defaults.set(version.description, forKey: "updatingTo")
        do {
            try tools.install(log) { [weak self] code in
                guard let self, self.isInstalling else { return }
                self.defaults.removeObject(forKey: "updatingTo")
                self.state = code == 0 ? .none : .failed(version)
            }
        } catch {
            defaults.removeObject(forKey: "updatingTo")
            state = .failed(version)
        }
    }
}

extension Updates {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// One question without cookies. Its answer is an address, and nothing is downloaded.
    nonisolated static func askGitHub() async throws -> AppVersion {
        var request = URLRequest(url: URL(string: repository + "/releases/latest")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "HEAD"
        // Without this, macOS would name its own version too.
        request.setValue("Arrive", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (_, answer) = try await session.data(for: request, delegate: NoRedirect())
        guard let answer = answer as? HTTPURLResponse, answer.statusCode == 302,
              let version = answer.value(forHTTPHeaderField: "Location").flatMap(AppVersion.init(release:))
        else { throw URLError(.badServerResponse) }
        return version
    }

    /// Starts a program that lives on when Arrive quits, because it swaps
    /// Arrive. It gets a session of its own and none of Arrive's open files:
    /// with the lock on the data folder, the new Arrive couldn't start. It
    /// writes to a file, because nobody would read a pipe any more.
    nonisolated static func spawn(_ arguments: [String], log: URL) throws -> pid_t {
        func check(_ code: Int32) throws { if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) } }
        var files: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&files))
        defer { posix_spawn_file_actions_destroy(&files) }
        try check(posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_addopen(&files, 1, log.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600))
        try check(posix_spawn_file_actions_adddup2(&files, 1, 2))
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        try check(posix_spawnattr_setsigmask(&attributes, &none))
        try check(posix_spawnattr_setsigdefault(&attributes, &all))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                              | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        var words: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        words.append(nil)
        defer { words.forEach { free($0) } }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, arguments[0], &files, &attributes, words, environ))
        return pid
    }

    nonisolated static func wait(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 { if errno != EINTR { return -1 } }
        return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
    }

    /// `Arrive --update` starts the script and ends at once, like a click on
    /// Update whose Arrive has already quit. Nil if Arrive was started normally.
    nonisolated static func run(_ arguments: [String]) -> Int32? {
        guard arguments.dropFirst().first == "--update" else { return nil }
        guard let script = Bundle.main.url(forResource: "get", withExtension: "sh"), isInstalled(Bundle.main.bundleURL) else {
            print("This Arrive isn’t in an Applications folder, so it can’t update itself.")
            return 1
        }
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Arrive/update.log")
        do { _ = try spawn(["/bin/bash", script.path], log: log) } catch { print(error.localizedDescription); return 1 }
        return 0
    }
}

/// One line under the panel's heading, only while there is something to do.
struct UpdateLine: View {
    @ObservedObject var updates: Updates
    /// Whether there are files on the notch. Quitting lets go of them.
    var files = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glass) private var glass

    static func text(_ state: Updates.State) -> String? {
        switch state {
        case .none: nil
        case .ready(let version): "Arrive \(version) is ready"
        case .installing(let version): "Getting Arrive \(version)…"
        case .failed: "The update didn’t work. Nothing was changed."
        }
    }

    static let filesNote = "Files on the notch are let go; the originals stay where they are."

    static func help(files: Bool) -> String {
        "Arrive closes for a few seconds and opens again. Your settings and timers stay." + (files ? " " + filesNote : "")
    }

    /// Only beside the button, while there is still a choice.
    static func note(_ state: Updates.State, files: Bool) -> String? {
        switch state {
        case .ready, .failed: files ? filesNote : nil
        case .none, .installing: nil
        }
    }

    var body: some View {
        if let text = Self.text(updates.state) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(glass.text(.accentColor, scheme)).accessibilityHidden(true)
                    Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if updates.isInstalling {
                        ProgressView().controlSize(.small).accessibilityLabel("Updating")
                    } else {
                        Button(retry ? "Try Again" : "Update") { updates.install() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .help(Self.help(files: files))
                    }
                }
                .frame(minHeight: 24)
                if let note = Self.note(updates.state, files: files) {
                    Text(note).font(.caption).foregroundStyle(.second).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var retry: Bool { if case .failed = updates.state { true } else { false } }
}
