import AppKit
import Darwin
import HubCore
import Network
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
        case none, ready(AppVersion), installing(AppVersion), failed(AppVersion, Problem)
    }

    /// What get.sh ended with. The numbers are explained at its stop().
    enum Problem: Int32 {
        case other = 1, offline = 10, gitHub = 11, full = 12, stuck = 13, start = 14, rights = 15
        /// This Mac is online, but GitHub can't be reached. The script can't tell.
        case unreachable = 100

        var text: String {
            switch self {
            case .offline: "No internet. Arrive will try again when you’re back online."
            case .unreachable: "Couldn’t reach GitHub. Check your internet connection, then try again."
            case .gitHub: "GitHub can’t send the update right now. Try again later."
            case .full: "The disk is too full for the update. Free up about 100 MB, then try again."
            case .stuck: "Arrive couldn’t close for the update. Close its open windows, then try again."
            case .start: "The new version didn’t start, so the old one is back."
            case .rights: "This Mac account can’t change the Applications folder. Update from an administrator’s account."
            case .other: "The update didn’t work. Nothing was changed."
            }
        }

        /// The line for Terminal would fail in the same way.
        var alsoInTerminal: Bool { self == .offline || self == .full || self == .rights }
    }

    /// Replaced in tests, which never go online or install anything.
    struct Tools {
        var latest: () async throws -> AppVersion
        /// Calls back only if this Arrive is still open when the script ends.
        var install: (URL, @escaping @MainActor @Sendable (Int32) -> Void) throws -> Void
        var isOnline: () async -> Bool = Updates.isOnline
        var pause: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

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
    /// A short trouble with the network passes without a word.
    static let pauses: [TimeInterval] = [5, 20, 60]
    /// The same line as in the README.
    static let line = "curl -fsSL https://raw.githubusercontent.com/RahulAdyaa/arrive-app/main/get.sh | bash"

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
    private var again: Task<Void, Never>?
    /// Failed clicks in a row, also across the restart after a failed swap.
    private var failures: Int {
        get { defaults.integer(forKey: "updateFailures") }
        set { if newValue == 0 { defaults.removeObject(forKey: "updateFailures") } else { defaults.set(newValue, forKey: "updateFailures") } }
    }

    /// After two failures, the panel also offers the line for Terminal.
    var needsWayOut: Bool {
        switch state {
        case .ready: failures >= 2
        case .failed(_, let problem): failures >= 2 && !problem.alsoInTerminal
        case .none, .installing: false
        }
    }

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
        if let wanted, version < wanted { failures += 1 }
        if state == .none { failures = 0 }
        run()
        return wanted.map { version >= $0 ? "Arrive is up to date. This is \(version)." : "The update didn’t start, so Arrive \(version) is back." }
    }

    private func saved(_ key: String) -> AppVersion? { defaults.string(forKey: key).flatMap { AppVersion($0) } }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func close() {
        stop()
        again?.cancel()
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
            failures = 0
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

    /// `Arrive --update-now` is a click on Update right after the start, also
    /// without a newer version. The test on GitHub's Macs uses it, because
    /// there Arrive is still open and the script's parent, as after a click.
    func installNow() {
        guard let current else { return }
        state = .ready(current)
        install()
    }

    func install() {
        let version: AppVersion
        switch state {
        case .ready(let next), .failed(let next, _): version = next
        case .none, .installing: return
        }
        again?.cancel()
        state = .installing(version)
        run(version, pauses: Self.pauses)
    }

    private func run(_ version: AppVersion, pauses: [TimeInterval]) {
        guard let log else { return }
        // The new Arrive reads this. This one is closed by then.
        defaults.set(version.description, forKey: "updatingTo")
        do {
            try tools.install(log) { [weak self] code in self?.ended(code, version, pauses: pauses) }
        } catch { ended(1, version, pauses: []) }
    }

    /// Only an Arrive that is still open gets here, so nothing was swapped.
    private func ended(_ code: Int32, _ version: AppVersion, pauses: [TimeInterval]) {
        guard isInstalling else { return }
        defaults.removeObject(forKey: "updatingTo")
        guard code != 0 else { state = .none; return }
        let problem = Problem(rawValue: code) ?? .other
        guard problem == .offline || problem == .gitHub else { return fail(version, problem) }
        again = Task { [weak self, tools] in
            if let pause = pauses.first {
                do { try await tools.pause(pause) } catch { return }
                guard let self, self.isInstalling else { return }
                self.run(version, pauses: Array(pauses.dropFirst()))
                return
            }
            let online = await tools.isOnline()
            guard let self, !Task.isCancelled, self.isInstalling else { return }
            guard problem == .offline else { return self.fail(version, problem) }
            self.fail(version, online ? .unreachable : .offline)
            if !online { await self.waitForInternet() }
        }
    }

    private func fail(_ version: AppVersion, _ problem: Problem) {
        failures += 1
        state = .failed(version, problem)
    }

    /// Arrive said that it would try again, so it does. A click comes first.
    private func waitForInternet() async {
        repeat {
            do { try await tools.pause(15) } catch { return }
        } while await !tools.isOnline()
        guard !Task.isCancelled, case .failed(_, .offline) = state else { return }
        again = nil
        install()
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

    /// Asks macOS, not a server.
    nonisolated static func isOnline() async -> Bool {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        let paths = AsyncStream<Bool> { answers in
            monitor.pathUpdateHandler = { answers.yield($0.status == .satisfied) }
            monitor.start(queue: DispatchQueue(label: "local.arrive.online"))
        }
        for await online in paths { return online }
        return false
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
}

/// One line under the panel's heading, only while there is something to do.
struct UpdateLine: View {
    @ObservedObject var updates: Updates
    /// Whether there are files on the notch. Quitting clears them.
    var files = false
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glass) private var glass

    static func text(_ state: Updates.State) -> String? {
        switch state {
        case .none: nil
        case .ready(let version): "Arrive \(version) is ready"
        case .installing(let version): "Getting Arrive \(version)…"
        case .failed(_, let problem): problem.text
        }
    }

    static let filesNote = "Updating clears the files on the notch. The originals stay."

    static let wayOut = "Still stuck? Update in Terminal instead: copy the line, open Terminal, paste it and press Return."
    static let copiedNote = "Copied. Now open Terminal, paste the line with ⌘V and press Return."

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
                if updates.needsWayOut {
                    HStack(spacing: 8) {
                        Text(copied ? Self.copiedNote : Self.wayOut).font(.caption).foregroundStyle(.second)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Copy Line") {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(Updates.line, forType: .string)
                        }
                        .buttonStyle(.bordered).controlSize(.small).help(Updates.line)
                    }
                }
                if let note = Self.note(updates.state, files: files) {
                    Text(note).font(.caption).foregroundStyle(.second).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var retry: Bool { if case .failed = updates.state { true } else { false } }
}
