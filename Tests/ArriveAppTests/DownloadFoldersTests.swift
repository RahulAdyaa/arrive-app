import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

/// Downloads that are saved somewhere else. Made-up folders and files only.
@MainActor struct DownloadFoldersTests {
    @MainActor private final class Rig {
        let base = URL(fileURLWithPath: "/private/tmp/ArF-" + UUID().uuidString.prefix(8))
        let suite = "Folders-" + UUID().uuidString
        let defaults: UserDefaults
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var sent: [Activity] = []

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            for name in ["Downloads", "Movies/Films"] { try FileManager.default.createDirectory(at: folder(name), withIntermediateDirectories: true) }
        }
        func folder(_ name: String) -> URL { base.appendingPathComponent(name, isDirectory: true) }
        func downloads() -> BrowserDownloads { BrowserDownloads(folder: folder("Downloads"), now: { [unowned self] in now }, size: { _ in 1000 }) }
        func model(_ downloads: BrowserDownloads? = nil) throws -> HubModel {
            let model = HubModel(defaults: defaults, browserDownloads: downloads ?? self.downloads())
            model.paths = try HubPaths(directory: base.appendingPathComponent("run"))
            return model
        }
        func close(_ models: HubModel...) {
            models.forEach { $0.stop() }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
    }

    /// A browser's own report to macOS, about a made-up file.
    private func publish(_ file: URL) -> Progress {
        let progress = Progress(parent: nil, userInfo: [.fileOperationKindKey: Progress.FileOperationKind.downloading, .fileURLKey: file])
        progress.kind = .file
        progress.totalUnitCount = 1000
        progress.completedUnitCount = 100
        progress.publish()
        return progress
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    /// What Brave does: no name until the end. The whole way, through macOS.
    @Test func aHiddenNameBecomesTheBrowsersInTheOpenNotch() async throws {
        let rig = try Rig(), downloads = rig.downloads(), model = try rig.model(downloads)
        defer { rig.close(model) }
        downloads.browser = { _ in SourceApp(pid: 7, name: "Brave Browser", bundle: "com.brave.Browser") }
        model.toggleBrowserDownloads()
        let film = publish(rig.folder("Downloads").appendingPathComponent("Unconfirmed 42.crdownload"))
        defer { film.unpublish() }
        try await until { downloads.isWatching }
        rig.now += 2; downloads.tick()
        try await until { NotchPeek(model: model).rows.first?.title == "Download from Brave Browser" }
        let row = try #require(NotchPeek(model: model).rows.first)
        #expect(row.showsBar && row.progress == 0.1 && row.size == "100 bytes of 1 KB")
        #expect(row.appBundle == "com.brave.Browser" && !row.isNamed)
    }

    /// Through macOS itself: it reports only files right inside a folder.
    @Test func anAddedFolderIsHeardAndARemovedOneIsNot() async throws {
        let rig = try Rig(), downloads = rig.downloads(), model = try rig.model(downloads)
        defer { rig.close(model) }
        downloads.browser = { _ in nil }
        model.toggleBrowserDownloads()
        model.addDownloadFolders([rig.folder("Movies")])
        let film = publish(rig.folder("Movies").appendingPathComponent("Film.mkv.crdownload"))
        let other = publish(rig.folder("Movies/Films").appendingPathComponent("Other.mkv.crdownload"))
        defer { film.unpublish(); other.unpublish() }
        try await until { downloads.isWatching }
        try await Task.sleep(for: .milliseconds(300))
        rig.now += 2
        downloads.tick()
        #expect(model.store.records.values.map(\.activity.title) == ["Film.mkv"])
        // Its row goes with the folder.
        model.removeDownloadFolder(rig.folder("Movies"))
        #expect(model.store.records.isEmpty && !downloads.isWatching)
        rig.now += 2
        downloads.tick()
        #expect(model.store.records.isEmpty)
        // The one inside it is a folder of its own.
        model.addDownloadFolders([rig.folder("Movies/Films")])
        try await until { downloads.isWatching }
        rig.now += 2
        downloads.tick()
        #expect(model.store.records.values.map(\.activity.title) == ["Other.mkv"])
    }

    @Test func theChoiceSurvivesARestart() throws {
        let rig = try Rig(), first = try rig.model()
        first.addDownloadFolders([rig.folder("Movies"), rig.folder("Movies/Films")])
        first.removeDownloadFolder(rig.folder("Movies"))
        let second = try rig.model()
        defer { rig.close(first, second) }
        #expect(second.downloadFolders.map(\.path) == [rig.folder("Movies/Films").path])
        // Only the switch makes Arrive listen anywhere.
        #expect(!second.showBrowserDownloads && !second.browserDownloads.isOn)
        second.toggleBrowserDownloads()
        #expect(second.browserDownloads.folders.map(\.lastPathComponent) == ["Downloads", "Films"])
    }

    @Test func eachFolderCountsOnceAndDownloadsIsAlwaysIn() throws {
        let rig = try Rig(), model = try rig.model()
        defer { rig.close(model) }
        let link = rig.folder("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rig.folder("Movies"))
        model.addDownloadFolders([rig.folder("Downloads"), rig.folder("Movies"), link, rig.folder("Movies")])
        #expect(model.downloadFolders.map(\.path) == [rig.folder("Movies").path])
        model.removeDownloadFolder(rig.folder("Downloads"))
        #expect(model.browserDownloads.folders.first?.path == rig.folder("Downloads").path)
        model.addDownloadFolders((1...7).map { rig.folder("More \($0)") })
        #expect(model.downloadFolders.count == HubModel.mostDownloadFolders)
        #expect(model.notice == "Arrive can watch 5 folders besides Downloads. Remove one first.")
    }

    @Test func aDamagedSettingIsIgnored() throws {
        let rig = try Rig()
        rig.defaults.set(["", "relative", 7, "/private/tmp/fine"] as [Any], forKey: "downloadFolders")
        let model = try rig.model()
        defer { rig.close(model) }
        #expect(model.downloadFolders.map(\.path) == ["/private/tmp/fine"])
    }

    /// Two files of one size and no name yet, in two folders.
    @Test func theEndBelongsToTheFolderOfTheFile() throws {
        let rig = try Rig(), downloads = rig.downloads()
        defer { rig.close() }
        downloads.browser = { _ in nil }
        downloads.onActivity = { rig.sent.append($0) }
        downloads.more = [rig.folder("Movies")]
        var reports: [BrowserDownloads.Report] = []
        for name in ["Downloads", "Movies"] {
            let sample = BrowserDownloads.Sample(file: rig.folder(name).appendingPathComponent("Unconfirmed 1.crdownload"), done: 1000, total: 1000, downloading: true)
            reports.append(.init { sample })
            downloads.add(reports.last!, in: rig.folder(name))
            rig.now += 0.1
        }
        rig.now += 2
        downloads.tick()
        let ids = rig.sent.map(\.id)
        try #require(Set(ids).count == 2)
        reports.forEach(downloads.end)
        downloads.finished(rig.folder("Movies").appendingPathComponent("Film.mkv"))
        #expect(rig.sent.last?.title == "Film.mkv" && rig.sent.last?.id == ids[1])
        // Not in a folder that is watched.
        downloads.finished(rig.folder("Movies/Films").appendingPathComponent("Other.mkv"))
        #expect(!rig.sent.contains { $0.title == "Other.mkv" })
    }

    @Test func turningItOnNamesTheFolders() throws {
        let rig = try Rig(), model = try rig.model()
        defer { rig.close(model) }
        model.toggleBrowserDownloads()
        #expect(model.notice == "Shows files saved directly in Downloads.")
        model.addDownloadFolders([rig.folder("Movies")])
        #expect(model.notice == "Shows files saved directly in Downloads and Movies.")
        model.addDownloadFolders([rig.folder("Movies/Films"), rig.folder("More"), rig.folder("Even more")])
        #expect(model.notice == "Shows files saved directly in Downloads, Movies, Films and 2 more.")
        // Off says nothing, and a folder can still be prepared.
        model.toggleBrowserDownloads()
        model.removeDownloadFolder(rig.folder("More"))
        #expect(model.notice == nil)
    }

    /// Nobody has to find a switch. Off stays off.
    @Test func downloadsAreOnFromTheStart() throws {
        let rig = try Rig()
        func start() throws -> HubModel {
            let model = HubModel(defaults: rig.defaults, browserDownloads: rig.downloads(), downloadsAtFirst: true)
            model.paths = try HubPaths(directory: rig.base.appendingPathComponent("run"))
            return model
        }
        let first = try start()
        #expect(first.showBrowserDownloads && first.browserDownloads.isOn && first.notice == nil)
        first.toggleBrowserDownloads()
        let second = try start()
        defer { rig.close(first, second) }
        #expect(!second.showBrowserDownloads && !second.browserDownloads.isOn)
    }

    private func download(_ model: HubModel, _ state: ActivityState, ended: Date, source: String = DownloadInfo.localSource) throws -> ActivityKey {
        let job = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1, title: "Film.mkv", state: state, startedAt: ended - 60,
                           updatedAt: ended, download: DownloadInfo(isLarge: true, endedAt: state == .running ? nil : ended))
        try model.accept(job)
        return job.key
    }

    /// A finished one leaves by itself, but never before somebody has seen it
    /// and never from under the pointer.
    @Test func aFinishedDownloadLeavesOnceItWasSeen() throws {
        let rig = try Rig(), model = try rig.model(), end = Date()
        defer { rig.close(model) }
        let done = try download(model, .succeeded, ended: end), stopped = try download(model, .cancelled, ended: end)
        let failed = try download(model, .failed, ended: end), running = try download(model, .running, ended: end)
        let chrome = try download(model, .succeeded, ended: end, source: DownloadInfo.source)
        let build = Activity(source: "cli", id: UUID().uuidString.lowercased(), seq: 1, title: "make", state: .succeeded, startedAt: end - 60, updatedAt: end)
        try model.accept(build)
        func left() -> Set<ActivityKey> { Set(model.store.records.keys) }
        let all: Set = [done, stopped, failed, running, chrome, build.key]
        model.tidyDownloads(at: end + 9000)
        #expect(left() == all)
        for surface in [AgentUsage.Surface.hover, .details] {
            model.setListVisible(surface, true)
            model.tidyDownloads(at: end + 9000)
            #expect(left() == all)
            model.setListVisible(surface, false)
        }
        model.tidyDownloads(at: end + 299)
        #expect(left() == all)
        // One that ends later hasn't been seen.
        let late = try download(model, .succeeded, ended: end + 10)
        model.tidyDownloads(at: end + 301)
        #expect(left() == [failed, running, build.key, late])
    }

    @Test func aDownloadThatEndsInFrontOfYouWasSeen() throws {
        let rig = try Rig(), model = try rig.model(), end = Date()
        defer { rig.close(model) }
        model.setListVisible(.details, true)
        _ = try download(model, .succeeded, ended: end)
        model.setListVisible(.details, false)
        model.tidyDownloads(at: end + 301)
        #expect(model.store.records.isEmpty)
    }

    /// Without anybody calling it, once the list is closed.
    @Test func leavingNeedsNoFurtherClick() async throws {
        let rig = try Rig(), model = try rig.model()
        defer { rig.close(model) }
        _ = try download(model, .succeeded, ended: Date() - HubModel.downloadStays + 0.2)
        model.setListVisible(.hover, true)
        model.setListVisible(.hover, false)
        #expect(!model.store.records.isEmpty)
        try await until { model.store.records.isEmpty }
    }
}
