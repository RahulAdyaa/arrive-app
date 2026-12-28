import AppKit
import ArriveIPC
import HubCore
import Testing
@testable import Arrive

@MainActor
struct ChromeGroupTests {
    @Test func downloadProgressNeverDecidesCompletion() throws {
        let model = HubModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.stop() }
        for (title, detail) in [("Download", "Finishing in Chrome"),
                                ("Download paused", "Resume in Chrome"),
                                ("Download interrupted", "Resume in Chrome")] {
            let job = Activity(source: "chrome.downloads", id: UUID().uuidString.lowercased(), seq: 1,
                               title: title, state: .running, progress: 1, startedAt: .now, updatedAt: .now)
            try model.accept(job)
            let row = JobPresentation(try #require(model.store.records[job.key]), model: model)
            #expect(row.status == .running && row.downloadDetail == detail)
            #expect(row.spokenLabel(at: .now).contains(detail))
            #expect(!row.canReveal)
            #expect(NotchEvent(running: job, progress: 1, model: model).subtitle == detail)
        }
        #expect(model.active.count == 3)
    }

    @Test func revealFollowsTheLiveDownloadAcrossReorderingAndDisconnect() throws {
        let model = HubModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.stop() }
        var clicks: [ActivityKey] = []
        model.onReveal = { key, _ in clicks.append(key) }
        let now = Date()
        func add(_ source: String, title: String = "Download") throws -> Activity {
            let job = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 7,
                               title: title, state: .succeeded, progress: 1, startedAt: now, updatedAt: now,
                               action: ActivityAction(kind: "revealInFinder"))
            try model.accept(job)
            return job
        }
        let first = try add("chrome.downloads")
        let other = try add("third.party")
        model.updateReveal(first.key, seq: 6, available: true)
        model.updateReveal(other.key, seq: 7, available: true)
        model.reveal(first.key)
        model.reveal(other.key)
        #expect(clicks.isEmpty)
        model.updateReveal(first.key, seq: 7, available: true)
        let second = try add("chrome.downloads")
        model.updateReveal(second.key, seq: 7, available: true)
        #expect(NotchPeek(model: model).rows.filter(\.canReveal).count == 2)
        model.reveal(second.key)
        model.updateReveal(second.key, seq: 7, available: false)
        model.reveal(second.key)
        model.reveal(first.key)
        model.dismiss([first.key])
        model.reveal(first.key)
        #expect(clicks == [second.key, first.key])
        #expect(NotchPeek(model: model).rows.allSatisfy { !$0.canReveal })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARRIVE_TEST_BROWSER"] != nil))
    func twoChromeDownloadsAndMakeAlertOnce() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let suite = "arrive-mix-" + UUID().uuidString
        let work = URL(fileURLWithPath: "/private/tmp/" + suite)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let paths = try HubPaths(directory: work.appendingPathComponent("hub"))
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = HubModel(defaults: defaults)
        var alerts: [HubAlert] = []
        model.onAlert = { alerts.append($0) }
        let server = HubServer(paths: paths, onReveal: { key, seq, available in
            DispatchQueue.main.async { model.updateReveal(key, seq: seq, available: available) }
        }) { job in
            try DispatchQueue.main.sync { try model.accept(job) }
        }
        try server.start()
        defer { model.stop(); server.stop() }
        model.onReveal = { [weak server] key, seq in server?.reveal(key, seq: seq) }
        model.paths = paths
        let checkFailure = ProcessInfo.processInfo.environment["ARRIVE_TEST_DOWNLOADS_WITH_MUSIC"] == "1"
        let media = BrowserMedia()
        if checkFailure { media.start(paths: paths) }
        defer { media.stop() }
        let test = Process()
        test.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        test.arguments = [root.appendingPathComponent("Tests/Chrome/fixture.py").path, work.path]
        try test.run()
        let deadline = ContinuousClock.now.advanced(by: .seconds(50))
        var grouped = false, captured = false, earlyAlert = false
        let renderer = PeekCardRenderTests()
        while test.isRunning && .now < deadline {
            let jobs = model.visible.map(\.activity)
            if model.active.count == 3 && !grouped {
                grouped = true
                let downloads = jobs.filter { $0.source == "chrome.downloads" }
                #expect(downloads.count == 2)
                // Chrome can withhold the basename until the fixture confirms it.
                let noEarlyActions = downloads.allSatisfy { $0.action == nil }
                #expect(noEarlyActions)
                #expect(jobs.contains { $0.title == "make" && $0.source == "cli" })
                let hover = NotchPeek(model: model)
                try renderer.render(hover, summary: Summary(model), dark: true, name: "before-wait",
                                    date: Date(), outputKey: "ARRIVE_TEST_Q4")
                model.waitForJobs(hover.selection)
                print("Q4 group started with \(downloads.count) downloads and make")
            }
            if !captured && jobs.filter({ model.canReveal($0) }).count == 2 {
                captured = true
                if checkFailure {
                    // Break the independent media link while both real downloads
                    // still have live Reveal routes and make is still running.
                    let client = try MediaClient(paths: paths)
                    let update = MediaSnapshot(id: String(repeating: "a", count: 32), seq: 1,
                                               site: .youtubeMusic, state: .playing, ageMs: 1200,
                                               title: "Example", controls: [.pause])
                    try client.forward(MediaWire.encode(.snapshot(update)), receivedAt: .now)
                    let startBy = ContinuousClock.now + .seconds(1)
                    while media.current == nil && ContinuousClock.now < startBy {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(media.current?.site == .youtubeMusic)
                    let invalid = Data("{}\n".utf8)
                    let written = invalid.withUnsafeBytes { Darwin.write(client.descriptor, $0.baseAddress!, $0.count) }
                    #expect(written == invalid.count)
                    let closeBy = ContinuousClock.now + .seconds(1)
                    while media.current != nil && ContinuousClock.now < closeBy {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(media.current == nil)
                    #expect(model.active.contains { $0.source == "cli" })
                    #expect(jobs.filter { model.canReveal($0) }.count == 2)
                }
                let named = Set(jobs.filter { model.canReveal($0) }.map(\.title))
                // Chrome may disambiguate or replace the requested name. Compare
                // to its actual on-disk basenames, without logging either set.
                let saved = try FileManager.default.contentsOfDirectory(
                    at: work.appendingPathComponent("downloads"), includingPropertiesForKeys: nil)
                let correctNames = named.count == 2 && named == Set(saved.map(\.lastPathComponent))
                #expect(correctNames)
                try renderer.render(NotchPeek(model: model), summary: Summary(model), dark: true,
                                    name: "reveal", date: Date(), outputKey: "ARRIVE_TEST_Q4")
                model.toggleDownloadFileNames()
                let hidden = NotchPeek(model: model)
                let privateRows = hidden.rows.filter(\.canReveal)
                let redacted = privateRows.count == 2 && privateRows.allSatisfy { $0.title == "Download" }
                #expect(redacted)
                try renderer.render(hidden, summary: Summary(model), dark: true, name: "hidden",
                                    date: Date(), outputKey: "ARRIVE_TEST_Q4")
                model.toggleDownloadFileNames()
            }
            if model.store.group?.isReady != true && !alerts.isEmpty { earlyAlert = true }
            try await Task.sleep(for: .milliseconds(100))
        }
        if test.isRunning { test.terminate(); throw HubError.timeout }
        try #require(test.terminationStatus == 0)
        print("Q4 rows \(model.visible.count), alerts \(alerts.count), ready \(model.store.group?.readyCount ?? 0)")
        #expect(grouped && captured)
        #expect(!earlyAlert)
        #expect(model.store.group?.readyCount == 3)
        #expect(alerts == [.allReady(3)])
        #expect(!model.visible.contains { model.canReveal($0.activity) })
        try renderer.render(NotchPeek(model: model), summary: Summary(model), dark: true,
                            name: "ready", date: Date(), outputKey: "ARRIVE_TEST_Q4")
    }
}
