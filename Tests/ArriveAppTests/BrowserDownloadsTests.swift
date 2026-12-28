import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

@MainActor struct BrowserDownloadsTests {
    /// Stands in for one browser's progress. No browser and no real folder.
    @MainActor private final class Rig {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var sent = [Activity](), withdrawn = [ActivityKey](), chrome = [BrowserDownloads.Twin](), sizes = [String: Int64]()
        nonisolated let folder = URL(fileURLWithPath: "/private/tmp/made-up-downloads")
        lazy var downloads = BrowserDownloads(folder: folder, now: { [unowned self] in now },
                                              size: { [unowned self] in sizes[$0.lastPathComponent] })
        init() {
            downloads.onActivity = { [unowned self] in sent.append($0) }
            downloads.onWithdraw = { [unowned self] in withdrawn.append($0) }
            downloads.chrome = { [unowned self] in chrome }
        }
        func pass(_ seconds: TimeInterval) { now += seconds; downloads.tick() }
        func finish(_ name: String) { downloads.finished(folder.appendingPathComponent(name)) }
        func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    }

    @MainActor private final class Transfer {
        var sample = BrowserDownloads.Sample()
        var report: BrowserDownloads.Report!
        init(_ rig: Rig) { report = BrowserDownloads.Report { [unowned self] in sample }; rig.downloads.add(report) }
        func at(_ done: Int64, of total: Int64?, _ url: URL) {
            sample = .init(file: url, done: done, total: total, downloading: true)
        }
    }

    @Test func aKnownSizeRunsThenSucceedsUnderItsRealName() throws {
        let rig = Rig(), a = Transfer(rig)
        rig.pass(1)
        #expect(rig.sent.isEmpty)
        a.at(250, of: 1000, rig.file("Unconfirmed 42.crdownload"))
        a.sample.eta = 30
        rig.pass(1)
        let running = try #require(rig.sent.last)
        #expect(running.state == .running && running.title == "Download" && running.progress == 0.25)
        #expect(running.eta == rig.now.addingTimeInterval(30) && running.source == DownloadInfo.localSource)
        a.at(1000, of: 1000, rig.file("Unconfirmed 42.crdownload"))
        rig.downloads.end(a.report)
        #expect(rig.sent.last?.state == .running)
        rig.sizes["Report.pdf"] = 1000
        rig.finish("Report.pdf")
        let done = try #require(rig.sent.last)
        #expect(done.state == .succeeded && done.title == "Report.pdf" && done.progress == 1 && done.id == running.id)
        #expect(rig.downloads.file(done.key) == rig.file("Report.pdf") && !rig.downloads.isWatching)
        let count = rig.sent.count
        rig.finish("Report.pdf"); rig.pass(60)
        #expect(rig.sent.count == count)
    }

    /// Asked once, while the file is still being written. It stays known after
    /// the download has stopped.
    @Test func aRowKnowsItsBrowserUntilItIsCleared() async throws {
        let rig = Rig(), a = Transfer(rig), arc = SourceApp(pid: 7, name: "Arc", bundle: "made.up.arc")
        var asked: [URL] = []
        rig.downloads.browser = { asked.append($0); return arc }
        a.at(100, of: 1000, rig.file("a.zip.crdownload"))
        rig.pass(2)
        let key = try #require(rig.sent.last).key
        #expect(rig.downloads.source(key) == .file(rig.file("a.zip.crdownload")))
        for _ in 0..<50 where rig.downloads.source(key) != .app(arc) { try await Task.sleep(for: .milliseconds(2)) }
        rig.pass(1); rig.pass(1)
        #expect(rig.downloads.source(key) == .app(arc) && asked.count == 1)
        a.sample.cancelled = true
        rig.downloads.end(a.report)
        #expect(rig.sent.last?.state == .cancelled && rig.downloads.source(key) == .app(arc))
        rig.downloads.forget(key)
        #expect(rig.downloads.source(key) == nil)
    }

    @Test func allBytesAreEnoughWithoutTheBrowsersMessage() {
        let rig = Rig(), a = Transfer(rig)
        a.at(1000, of: 1000, rig.file("Photos.zip.crdownload"))
        rig.pass(2)
        rig.downloads.end(a.report)
        rig.pass(2.1)
        #expect(rig.sent.last?.state == .succeeded && rig.sent.last?.title == "Photos.zip")
    }

    @Test func anUnknownSizeNeedsTheMessage() {
        let rig = Rig(), good = Transfer(rig), bad = Transfer(rig)
        good.at(700, of: nil, rig.file("Unconfirmed 1.crdownload"))
        bad.at(300, of: nil, rig.file("Unconfirmed 2.crdownload"))
        rig.pass(2)
        #expect(rig.sent.allSatisfy { $0.state == .running && $0.progress == nil })
        rig.downloads.end(good.report); rig.downloads.end(bad.report)
        rig.sizes["a.csv"] = 700
        rig.finish("a.csv")
        #expect(rig.sent.last?.state == .succeeded && rig.sent.last?.title == "a.csv")
        rig.pass(3.1)
        #expect(rig.sent.last?.state == .cancelled)
        #expect(Set(rig.sent.map(\.id)).count == 2)
    }

    @Test func aBrokenDownloadContinuesInTheSameRow() {
        let rig = Rig(), first = Transfer(rig)
        first.at(400, of: 1000, rig.file("Unconfirmed 1.crdownload"))
        rig.pass(2)
        rig.downloads.end(first.report)
        // Chrome publishes the retry before it knows the size again.
        let retry = Transfer(rig)
        rig.pass(4)
        #expect(rig.sent.last?.state == .running)
        retry.at(450, of: 1000, rig.file("Unconfirmed 9.crdownload"))
        rig.pass(1)
        #expect(rig.sent.last?.progress == 0.45 && Set(rig.sent.map(\.id)).count == 1)
        rig.downloads.end(retry.report)
        rig.pass(3.1)
        #expect(rig.sent.last?.state == .cancelled && !rig.downloads.isWatching)
    }

    @Test func twoAtOnceKeepTheirOwnNamesAndResults() {
        let rig = Rig(), a = Transfer(rig), b = Transfer(rig)
        a.at(100, of: 100, rig.file("Unconfirmed 1.crdownload"))
        b.at(50, of: 200, rig.file("Unconfirmed 2.crdownload"))
        rig.pass(2)
        let ids = rig.sent.suffix(2).map(\.id)
        rig.downloads.end(b.report); rig.downloads.end(a.report)
        rig.sizes["A.zip"] = 100
        rig.finish("A.zip")
        rig.pass(3.1)
        let last = Dictionary(rig.sent.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        #expect(last[ids[0]]?.state == .succeeded && last[ids[0]]?.title == "A.zip")
        #expect(last[ids[1]]?.state == .cancelled && last[ids[1]]?.title == "Download")
    }

    @Test func theExtensionsRowWins() {
        let rig = Rig(), a = Transfer(rig)
        a.at(10, of: 100, rig.file("Notes.txt.crdownload"))
        rig.pass(2)
        #expect(rig.sent.count == 1)
        rig.chrome = [.init(title: "Notes.txt", start: rig.now - 2)]
        rig.pass(1)
        #expect(rig.withdrawn == [rig.sent[0].key] && rig.sent.last?.state == .cancelled)
        let count = rig.sent.count
        // One extension row can't hide a second, different download.
        let b = Transfer(rig)
        b.at(10, of: 300, rig.file("Other.txt.crdownload"))
        rig.pass(2)
        #expect(rig.sent.count == count + 1 && rig.sent.last?.title == "Other.txt")
        a.at(100, of: 100, rig.file("Notes.txt.crdownload"))
        rig.downloads.end(a.report)
        rig.finish("Notes.txt")
        #expect(!rig.sent.contains { $0.state == .succeeded })
    }

    /// Chrome's own row and what macOS reports, for the same file or not.
    private func hidden(_ url: String, total: Int64? = 1000, title: String, from start: TimeInterval = 0,
                        size: Int64? = 1000, ended: TimeInterval? = nil) -> Bool {
        let rig = Rig()
        rig.chrome = [.init(title: title, start: rig.now + start, total: size, end: ended.map { rig.now + $0 })]
        let a = Transfer(rig)
        a.at(10, of: total, rig.file(url))
        rig.pass(2)
        return rig.sent.isEmpty
    }

    @Test func theSameChromeDownloadShowsOnce() {
        #expect(hidden("Unconfirmed 7.crdownload", title: "Plan.pdf"))
        // Chrome's row starts with the click, the file only once a place is chosen.
        #expect(hidden("Unconfirmed 7.crdownload", title: "Plan.pdf", from: -300))
        #expect(hidden("Unconfirmed 7.crdownload", total: nil, title: "Plan.pdf", from: -1, size: nil))
        #expect(hidden("Plan.pdf.crdownload", total: nil, title: "Plan.pdf", from: -300, size: nil))
        let long = String(repeating: "a", count: 70)
        #expect(hidden(long + ".pdf.crdownload", title: String(repeating: "a", count: 55) + "….pdf"))
    }

    @Test func anotherBrowsersDownloadIsNeverHidden() {
        // At the same moment, but another size or another name.
        #expect(!hidden("Unconfirmed 7.crdownload", title: "Plan.pdf", size: 2000))
        #expect(!hidden("Unconfirmed 7.crdownload", title: "Plan.pdf", size: nil))
        #expect(!hidden("Unconfirmed 7.crdownload", total: nil, title: "Plan.pdf"))
        #expect(!hidden("Other.pdf.crdownload", title: "Plan.pdf"))
        #expect(!hidden("Other.pdf.crdownload", title: "Downloads.zip", size: nil))
        // The same file again, after Chrome was done with it.
        #expect(!hidden("Plan.pdf.crdownload", title: "Plan.pdf", from: -60, ended: -30))
        #expect(!hidden("Unconfirmed 7.crdownload", title: "Plan.pdf", from: -3, ended: -2))
    }

    @Test func clearingChromesRowDoesNotBringOursBack() {
        let rig = Rig(), a = Transfer(rig)
        rig.chrome = [.init(title: "Plan.pdf", start: rig.now, total: 1000)]
        a.at(1000, of: 1000, rig.file("Unconfirmed 7.crdownload"))
        rig.pass(2)
        rig.downloads.end(a.report)
        rig.chrome = []
        rig.finish("Plan.pdf"); rig.pass(5)
        #expect(rig.sent.isEmpty && !rig.downloads.isWatching)
    }

    @Test func aWrongGuessIsTakenBack() throws {
        let rig = Rig()
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Browser-" + UUID().uuidString)), browserDownloads: rig.downloads)
        defer { model.stop() }
        let a = Transfer(rig), id = UUID().uuidString.lowercased(), start = rig.now
        a.at(10, of: nil, rig.file("Unconfirmed 7.crdownload"))
        rig.pass(2)
        func chrome(_ seq: Int, _ title: String) throws {
            try model.accept(Activity(source: DownloadInfo.source, id: id, seq: seq, title: title, state: .running,
                                      startedAt: start, updatedAt: rig.now, download: DownloadInfo(isLarge: false)))
        }
        func ours() -> [String] { model.visible.map(\.activity).filter { $0.source == DownloadInfo.localSource }.map(\.title) }
        #expect(ours() == ["Download"])
        try chrome(1, "Download")
        rig.pass(1)
        #expect(ours().isEmpty)
        // Now both have a name, and they are two files.
        try chrome(2, "Plan.pdf")
        a.at(20, of: nil, rig.file("Film.mov.crdownload"))
        rig.pass(1)
        #expect(ours() == ["Film.mov"])
    }

    @Test func aDownloadYouWaitForKeepsItsRow() throws {
        let defaults = try #require(UserDefaults(suiteName: "Browser-" + UUID().uuidString))
        let rig = Rig()
        let model = HubModel(defaults: defaults, browserDownloads: rig.downloads)
        defer { model.stop() }
        var incomplete = 0
        model.onAlert = { if case .groupIncomplete = $0 { incomplete += 1 } }
        let a = Transfer(rig), b = Transfer(rig)
        a.at(10, of: 1000, rig.file("Plan.pdf.crdownload"))
        b.at(10, of: 3000, rig.file("Film.mov.crdownload"))
        rig.pass(2)
        model.waitForSelection()
        #expect(model.store.group?.members.count == 2)
        // Chrome's extension connects late.
        try model.accept(Activity(source: DownloadInfo.source, id: UUID().uuidString.lowercased(), seq: 1, title: "Plan.pdf",
                                  state: .running, progress: 0.01, startedAt: rig.now - 2, updatedAt: rig.now,
                                  download: DownloadInfo(isLarge: false, total: 1000)))
        rig.pass(1)
        #expect(incomplete == 0 && model.store.group?.cancelledCount == 0)
        a.at(1000, of: 1000, rig.file("Plan.pdf.crdownload"))
        rig.downloads.end(a.report)
        rig.pass(2.1)
        #expect(model.store.group?.readyCount == 1)
    }

    @Test func turningItOffNeverSaysThatAnAwaitedDownloadStopped() throws {
        let rig = Rig(), a = Transfer(rig)
        rig.downloads.isAwaited = { _ in true }
        a.at(10, of: 100, rig.file("a.zip.crdownload"))
        rig.pass(2)
        rig.downloads.stop()
        // Without news the row turns into "Lost", which is the truth.
        #expect(rig.sent.map(\.state) == [.running] && rig.withdrawn.isEmpty && !rig.downloads.isWatching)
    }

    @Test func theBrowserLabelIsNotCutOff() {
        for source in [DownloadInfo.source, DownloadInfo.localSource, "github.actions"] {
            let label = ActivityKey(source: source, id: "1").sourceLabel ?? ""
            let width = (label as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .footnote)]).width
            #expect(width <= FlightRow.sourceWidth, "\(label)")
        }
    }

    @Test func copiesAndOtherFoldersAreNotDownloads() {
        let rig = Rig(), copy = Transfer(rig)
        copy.at(50, of: 100, rig.file("Movie.mov"))
        copy.sample.downloading = false
        rig.pass(3)
        rig.downloads.end(copy.report)
        rig.downloads.finished(URL(fileURLWithPath: "/private/tmp/elsewhere/Movie.mov"))
        rig.pass(5)
        #expect(rig.sent.isEmpty && !rig.downloads.isWatching)
    }

    @Test func namesAreCleanedAndTemporaryOnesDropped() {
        func name(_ value: String) -> String? { BrowserDownloads.name(of: URL(fileURLWithPath: "/tmp/" + value)) }
        #expect(name("a.zip.crdownload") == "a.zip" && name("b.dmg.download") == "b.dmg" && name("c.pdf") == "c.pdf")
        #expect(name("Unconfirmed 123.crdownload") == nil && name("x8Ks.zip.part") == nil && name(".com.google.Chrome.x") == nil)
        #expect(name("safe\u{202E}fdp.exe") == nil && name("a\nb.txt") == nil)
        #expect(name(String(repeating: "n", count: 100) + ".pdf").map { $0.count <= 60 && $0.hasSuffix(".pdf") } == true)
    }

    @Test func aLinkedFolderIsWatchedAtItsRealPlace() throws {
        let base = URL(fileURLWithPath: "/private/tmp/BrowserDownloads-" + UUID().uuidString)
        let real = base.appendingPathComponent("disk"), link = base.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(BrowserDownloads(folder: link).folder.path == real.path)
        #expect(real.path.hasPrefix("/private/"))
    }

    @Test func turningItOffLeavesNoRowBehind() throws {
        let rig = Rig(), a = Transfer(rig)
        a.at(10, of: 100, rig.file("a.zip.crdownload"))
        rig.pass(2)
        rig.downloads.stop()
        #expect(rig.withdrawn.count == 1 && !rig.downloads.isWatching)
        rig.downloads.end(a.report); rig.pass(5)
        #expect(rig.sent.last?.state == .cancelled && rig.sent.count == 2)
    }

    @Test func theModelShowsThemOnlyWhenAskedAndHidesNamesInBanners() throws {
        let defaults = try #require(UserDefaults(suiteName: "Browser-" + UUID().uuidString))
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        #expect(!model.showBrowserDownloads)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func job(_ seq: Int, _ state: ActivityState, id: String) -> Activity {
            Activity(source: DownloadInfo.localSource, id: id, seq: seq, title: "Secret plan.pdf", state: state,
                     progress: 1, startedAt: start, updatedAt: start.addingTimeInterval(60), download: DownloadInfo(isLarge: true))
        }
        let done = job(1, .succeeded, id: UUID().uuidString.lowercased())
        try model.accept(done)
        #expect(model.notificationContent(for: .succeeded(done)).body == "Download")
        #expect(model.title(for: done) == "Secret plan.pdf" && done.key.sourceLabel == "Browser")
        model.toggleDownloadFileNames()
        #expect(model.title(for: done) == "Download")
        let stopped = job(1, .cancelled, id: UUID().uuidString.lowercased())
        try model.accept(stopped)
        let row = try #require(model.store.records[stopped.key])
        #expect(JobPresentation(row, model: model).value(at: start) == "Stopped")
        #expect(!model.canReveal(done))
    }
}
