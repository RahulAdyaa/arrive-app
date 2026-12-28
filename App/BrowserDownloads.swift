import Foundation
import HubCore

/// What any browser reports to macOS about a file it saves, the same progress
/// the Finder draws on the icon. Nothing is read from the browser itself.
@MainActor
final class BrowserDownloads {
    struct Sample {
        var file: URL?
        var done: Int64 = 0
        var total: Int64?
        var eta: TimeInterval?
        var speed: Int?
        var cancelled = false
        var downloading = false
    }

    /// One published progress. A retry publishes another for the same file.
    final class Report {
        fileprivate weak var item: Item?
        fileprivate let read: @MainActor () -> Sample
        init(read: @escaping @MainActor () -> Sample) { self.read = read }
    }

    struct Twin {
        let title: String, start: Date
        var total: Int64?
        var end: Date?
        /// Chrome's row says this until it knows the file's name.
        var name: String? { ["Download", "Download paused", "Download interrupted"].contains(title) ? nil : title }
    }

    @MainActor fileprivate final class Item {
        var id = UUID().uuidString.lowercased()
        let folder: String
        let start: Date
        var report: Report?
        var last = Sample()
        var name: String?
        var ended: Date?
        var seq = 0
        var shown = false
        /// Chrome's own row has shown this very file.
        var isChromes = false
        init(_ report: Report, folder: String, start: Date) { self.report = report; self.folder = folder; self.start = start }

        var key: ActivityKey { ActivityKey(source: DownloadInfo.localSource, id: id) }
        var known: Bool { last.total != nil || last.done > 0 }
        var complete: Bool { last.total.map { last.done >= $0 } ?? false }

        func refresh() {
            guard let report else { return }
            let next = report.read()
            last = next
            if let file = next.file { name = BrowserDownloads.name(of: file) ?? name }
        }
    }

    var onActivity: ((Activity) -> Void)?
    var onWithdraw: ((ActivityKey) -> Void)?
    /// The Chrome extension's rows. They can pause and name the browser, so
    /// the same file never shows a second time.
    var chrome: () -> [Twin] = { [] }
    /// Somebody waits for this row, so it has to stay until its real end.
    var isAwaited: (ActivityKey) -> Bool = { _ in false }

    /// Which app writes a file. Asked once for each row, while it still has the
    /// file open.
    var browser: (URL) async -> SourceApp? = { await FileHolder.browser(of: $0) }
    var onBrowser: (() -> Void)?
    private var browsers = [ActivityKey: SourceApp]()
    private var places = [ActivityKey: URL]()

    /// The browser. Or the unfinished file, if nobody knows the browser.
    func source(_ key: ActivityKey) -> SourcePlace? {
        browsers[key].map(SourcePlace.app) ?? places[key].map(SourcePlace.file)
    }

    private func findBrowser(_ item: Item) {
        guard let file = item.last.file, places[item.key] == nil else { return }
        let key = item.key
        places[key] = file
        Task { [weak self, browser] in
            guard let app = await browser(file), let self, self.places[key] != nil else { return }
            self.browsers[key] = app
            self.onBrowser?()
        }
    }

    /// Looked up on first use, so nothing touches it while this is off.
    private(set) lazy var folder = Self.real(place ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
    private let place: URL?
    private let now: () -> Date
    private let size: (URL) -> Int64?
    private var items = [Item]()
    private var messages = [(file: URL, at: Date, used: Bool)]()
    private var files = [ActivityKey: URL]()
    private var tokens = [String: Any]()
    private var observer: NSObjectProtocol?
    private var timer: Timer?

    /// Folders besides Downloads. macOS reports only files right inside a
    /// folder, so one inside another has to be added itself.
    var more: [URL] = [] {
        didSet { if isOn { listen() } }
    }
    var folders: [URL] { [folder] + more.map(Self.real).filter { $0.path != folder.path } }
    var isOn: Bool { observer != nil }

    var isWatching: Bool { !items.isEmpty }
    func file(_ key: ActivityKey) -> URL? { files[key] }
    func forget(_ key: ActivityKey) {
        files[key] = nil
        browsers[key] = nil
        places[key] = nil
    }
    func speed(_ key: ActivityKey) -> Int? { items.first { $0.key == key }?.last.speed }

    init(folder: URL? = nil, now: @escaping () -> Date = { .now }, size: @escaping (URL) -> Int64? = BrowserDownloads.size) {
        place = folder
        self.now = now
        self.size = size
    }

    func start() {
        guard !isOn else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.DownloadFileFinished"), object: nil, queue: .main) { [weak self] message in
            guard let path = message.object as? String, path.hasPrefix("/") else { return }
            MainActor.assumeIsolated { self?.finished(URL(fileURLWithPath: path)) }
        }
        listen()
    }

    private func listen() {
        let next = folders
        for path in tokens.keys where !next.contains(where: { $0.path == path }) {
            tokens.removeValue(forKey: path).map(Progress.removeSubscriber)
            drop { $0.folder == path }
        }
        for folder in next where tokens[folder.path] == nil {
            tokens[folder.path] = Progress.addSubscriber(forFileURL: folder) { [weak self] progress in
                let link = Link(progress)
                Self.onMain { [weak self] in
                    // It may have been removed a moment ago.
                    guard self?.tokens[folder.path] != nil else { return }
                    self?.add(link.report, in: folder)
                }
                return { [weak self] in Self.onMain { [weak self] in self?.end(link.report) } }
            }
        }
    }

    func stop() {
        tokens.values.forEach(Progress.removeSubscriber)
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        tokens.removeAll()
        observer = nil
        timer?.invalidate()
        timer = nil
        messages.removeAll()
        drop { _ in true }
    }

    /// One that somebody waits for hasn't stopped. It turns into "Lost".
    private func drop(_ gone: (Item) -> Bool) {
        let shown = items.filter { gone($0) && $0.shown && !isAwaited($0.key) }
        items.removeAll(where: gone)
        for item in shown { withdraw(item) }
    }

    func add(_ report: Report, in place: URL? = nil) {
        let item = Item(report, folder: (place ?? folder).path, start: now())
        report.item = item
        items.append(item)
        // Only while something downloads.
        guard isOn, timer == nil else { return }
        let pulse = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        pulse.tolerance = 0.1
        RunLoop.main.add(pulse, forMode: .common)
        timer = pulse
    }

    func end(_ report: Report) {
        guard let item = report.item, items.contains(where: { $0 === item }) else { return }
        item.refresh()
        item.report = nil
        item.ended = now()
        settle()
    }

    /// Browsers send this once the finished file has its real name.
    func finished(_ file: URL) {
        let file = Self.real(file.deletingLastPathComponent()).appendingPathComponent(file.lastPathComponent)
        guard !items.isEmpty, folders.contains(where: { $0.path == file.deletingLastPathComponent().path }),
              !messages.contains(where: { $0.file.path == file.path }) else { return }
        messages.append((file, now(), false))
        settle()
    }

    func tick() {
        for item in items { item.refresh() }
        join()
        settle()
        var twins = chrome()
        for item in items where item.report != nil {
            if isChromes(item, among: &twins) {
                if item.shown { withdraw(item) }
            } else if item.last.downloading, item.known, now().timeIntervalSince(item.start) >= 1.5 {
                send(item, .running)
            }
        }
        if items.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    /// A lost connection ends one progress and starts another. It's the same
    /// file, so it keeps its row.
    private func join() {
        for fresh in items where fresh.report != nil && !fresh.shown && fresh.known {
            guard let old = items.first(where: {
                $0 !== fresh && $0.folder == fresh.folder && $0.report == nil && !$0.complete && !$0.last.cancelled && $0.last.total == fresh.last.total
                    && ($0.name == nil || fresh.name == nil || $0.name == fresh.name)
                    && (fresh.last.total != nil || ($0.name != nil && $0.name == fresh.name))
            }) else { continue }
            old.report = fresh.report
            old.report?.item = old
            old.last = fresh.last
            old.name = fresh.name ?? old.name
            old.ended = nil
            items.removeAll { $0 === fresh }
        }
    }

    private func settle() {
        let time = now()
        matchMessages()
        messages.removeAll { time.timeIntervalSince($0.at) > 5 }
        // A retry that hasn't said how big it is may belong to any of these.
        let undecided = items.contains { $0.report != nil && !$0.known }
        for item in items {
            guard let ended = item.ended else { continue }
            let waited = time.timeIntervalSince(ended)
            if files[item.key] != nil || (item.complete && waited >= 2) {
                finish(item, .succeeded)
            } else if item.last.cancelled || (!item.complete && waited >= (undecided ? 10 : 3)) {
                finish(item, .cancelled)
            }
        }
    }

    private func matchMessages() {
        for i in messages.indices where !messages[i].used {
            let file = messages[i].file
            let folder = file.deletingLastPathComponent().path
            let open = items.filter { $0.folder == folder && $0.ended != nil && $0.last.downloading && files[$0.key] == nil }
            let bytes = size(file)
            func fits(_ item: Item) -> Bool { bytes == nil || bytes == item.last.total ?? item.last.done }
            guard let item = open.first(where: { $0.name == file.lastPathComponent })
                    ?? open.first(where: { $0.name == nil && fits($0) })
                    ?? open.first(where: { bytes != nil && fits($0) }) else { continue }
            messages[i].used = true
            files[item.key] = file
            item.name = Self.name(of: file) ?? item.name
        }
    }

    private func finish(_ item: Item, _ state: ActivityState) {
        items.removeAll { $0 === item }
        var twins = chrome()
        guard item.last.downloading, !isChromes(item, among: &twins) else {
            files[item.key] = nil
            if item.shown { withdraw(item) }
            return
        }
        // It never got as far as a row, so there's nothing to call stopped.
        guard item.shown || state == .succeeded else { return }
        send(item, state)
    }

    private func isChromes(_ item: Item, among twins: inout [Twin]) -> Bool {
        let matches = twins.map { Self.same($0, item) }
        if let i = matches.firstIndex(of: .certain) ?? matches.firstIndex(of: .likely) {
            twins.remove(at: i)
            if matches[i] == .certain { item.isChromes = true }
            return !isAwaited(item.key)
        }
        // Its row may have been cleared since.
        return item.isChromes && !isAwaited(item.key)
    }

    private enum Match { case no, likely, certain }

    private static func same(_ twin: Twin, _ item: Item) -> Match {
        // Chrome's row starts with the click. The file comes later, once a
        // place is chosen. A row that ended before that is another download.
        guard twin.start.timeIntervalSince(item.start) <= 5,
              twin.end.map({ item.start.timeIntervalSince($0) <= 1 }) ?? true else { return .no }
        if let name = item.name, let other = twin.name, name != other { return .no }
        if let total = item.last.total, let other = twin.total { return total == other ? .certain : .no }
        if item.name != nil, twin.name != nil { return .certain }
        // A size on one side only means two files, not one.
        guard !item.known || (item.last.total == nil) == (twin.total == nil) else { return .no }
        return item.start.timeIntervalSince(twin.start) <= 5 ? .likely : .no
    }

    private func withdraw(_ item: Item) {
        send(item, .cancelled)
        item.shown = false
        onWithdraw?(item.key)
        forget(item.key)
        // A cleared row never returns. If this was a wrong guess, a new one can.
        item.id = UUID().uuidString.lowercased()
        item.seq = 0
    }

    private func send(_ item: Item, _ state: ActivityState) {
        let time = now()
        item.seq += 1
        item.shown = true
        if state == .running { findBrowser(item) }
        let sample = item.last
        let part = sample.total.map { min(1, max(0, Double(sample.done) / Double($0))) }
        let left = sample.eta.flatMap { state == .running && $0 > 0 && $0 < 604_800 ? time.addingTimeInterval($0) : nil }
        let end = state == .running ? nil : max(item.start, item.ended ?? time)
        onActivity?(Activity(source: DownloadInfo.localSource, id: item.id, seq: item.seq, title: item.name ?? "Download",
                             state: state, progress: state == .succeeded ? 1 : part, eta: left, startedAt: item.start,
                             updatedAt: time, action: state == .succeeded && files[item.key] != nil ? ActivityAction(kind: "revealInFinder") : nil,
                             download: DownloadInfo(isLarge: max(sample.done, sample.total ?? 0) > 50_000_000, endedAt: end,
                                                    total: sample.total.flatMap { $0 > 0 ? $0 : nil }, received: max(0, sample.done))))
    }

    /// macOS compares real paths. Foundation's own cleanup would turn
    /// /private/tmp into a link, and Downloads can be a link to another disk.
    nonisolated static func real(_ folder: URL) -> URL {
        guard let path = realpath(folder.path, nil) else { return folder }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    /// Chrome's "Unconfirmed 123" and Firefox's random ".part" say nothing.
    nonisolated static func name(of file: URL) -> String? {
        var name = file.lastPathComponent
        let kind = (name as NSString).pathExtension.lowercased()
        if kind == "part" { return nil }
        if ["crdownload", "download", "opdownload"].contains(kind) { name = (name as NSString).deletingPathExtension }
        guard !name.hasPrefix("."), name.range(of: "^Unconfirmed [0-9]+$", options: .regularExpression) == nil,
              !name.unicodeScalars.contains(where: { $0.properties.isBidiControl || $0.properties.generalCategory == .control })
        else { return nil }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count > 60 || name.unicodeScalars.count > 128 else { return name.isEmpty ? nil : name }
        // Cut like the extension does, so both rows of a file have one name.
        let end = "…" + (name.range(of: "\\.[A-Za-z0-9]{1,12}$", options: .regularExpression).map { String(name[$0]) } ?? "")
        var start = "", left = 128 - end.count
        for character in name.prefix(60 - end.count) {
            left -= character.unicodeScalars.count
            if left < 0 { break }
            start.append(character)
        }
        return start.isEmpty ? nil : start + end
    }

    nonisolated static func size(_ file: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64
    }

    /// Progress is safe to read from any thread. The report belongs to main.
    private final class Link: @unchecked Sendable {
        let report: Report
        init(_ progress: Progress) {
            report = Report {
                // The typed properties of a progress from another app stay
                // empty until something reads this dictionary.
                let info = progress.userInfo
                return Sample(file: info[.fileURLKey] as? URL, done: progress.completedUnitCount,
                              total: progress.totalUnitCount > 0 ? progress.totalUnitCount : nil,
                              eta: (info[.estimatedTimeRemainingKey] as? NSNumber)?.doubleValue,
                              speed: (info[.throughputKey] as? NSNumber).flatMap { $0.intValue > 0 ? $0.intValue : nil },
                              cancelled: progress.isCancelled,
                              downloading: info[.fileOperationKindKey] as? String == Progress.FileOperationKind.downloading.rawValue)
            }
        }
    }

    nonisolated private static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(work) }
        else { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
    }
}
