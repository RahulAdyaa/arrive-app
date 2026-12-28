import Foundation
import HubCore
import Testing
@testable import Arrive

/// How far a download is. A percentage only where the whole size is known.
@MainActor struct DownloadSizeTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test(arguments: [
        (120_000_000, 256_000_000, "120 of 256 MB"), (1_240_000_000, 3_400_000_000, "1.2 of 3.4 GB"),
        (40_000_000, 2_000_000_000, "40 MB of 2 GB"), (84_778_375, 8_215_958_974, "84.8 MB of 8.2 GB"), (0, 5_500_000, "0 of 5.5 MB"), (320, 500, "320 of 500 bytes"),
        (12_000, 48_300, "12 of 48 KB"), (999, 500, "500 of 500 bytes")
    ] as [(Int64, Int64, String)]) func aKnownSizeHasOneUnit(received: Int64, total: Int64, text: String) {
        #expect(DownloadInfo(isLarge: false, total: total, received: received).size == text)
    }

    @Test func anUnknownSizeSaysOnlyWhatHasArrived() {
        #expect(DownloadInfo(isLarge: false, received: 120_000_000).size == "120 MB so far")
        #expect(DownloadInfo(isLarge: false, received: 1_460_000).size == "1.5 MB so far")
        // Nothing yet, or an older helper that doesn't say it.
        #expect(DownloadInfo(isLarge: false, received: 0).size == nil)
        #expect(DownloadInfo(isLarge: false, total: 5_000_000).size == nil)
    }

    private func row(_ state: ActivityState = .running, progress: Double?, eta: Date? = nil, _ info: DownloadInfo,
                     source: String = DownloadInfo.localSource) throws -> JobPresentation {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Size-" + UUID().uuidString)), clock: { 0 })
        let job = Activity(source: source, id: UUID().uuidString.lowercased(), seq: 1, title: "made-up.zip", state: state, progress: progress,
                           eta: eta, startedAt: start, updatedAt: start + 30, download: info)
        try model.accept(job)
        return JobPresentation(try #require(model.visible.first), model: model)
    }

    @Test func aRunningRowShowsPercentAndSize() throws {
        let known = try row(progress: 0.47, eta: start + 90, DownloadInfo(isLarge: true, total: 256_000_000, received: 120_000_000))
        #expect(known.size == "120 of 256 MB")
        #expect(known.trailing(at: start + 30) == "47% · 120 of 256 MB · ~1m left")
        #expect(HoverJobs.subtitle(known, at: start + 30) == "120 of 256 MB · ~1m left")
        #expect(known.downloadLine(at: start + 30) == "120 of 256 MB · 1 min left" && known.showsBar)
        #expect(HoverJobs.trailing(known, at: start + 30) == "47%")
        #expect(known.spokenLabel(at: start + 30).contains("47%, 120 of 256 MB"))
        let unknown = try row(progress: nil, DownloadInfo(isLarge: true, received: 120_000_000))
        #expect(HoverJobs.subtitle(unknown, at: start + 30) == "120 MB so far")
        #expect(unknown.trailing(at: start + 30) == "120 MB so far")
        for text in [unknown.trailing(at: start + 30), HoverJobs.trailing(unknown, at: start + 30), unknown.spokenLabel(at: start + 30)] {
            #expect(!text.contains("%"))
        }
    }

    @Test func pausedAndStoppedOnesKeepTheirSize() throws {
        let paused = try row(progress: 0.47, DownloadInfo(isLarge: true, paused: true, total: 256_000_000, received: 120_000_000), source: DownloadInfo.source)
        #expect(HoverJobs.subtitle(paused, at: start + 30) == "Resume in Chrome · 120 of 256 MB")
        #expect(paused.trailing(at: start + 30) == "Resume in Chrome · 120 of 256 MB")
        let stopped = try row(.cancelled, progress: 0.47, DownloadInfo(isLarge: true, total: 256_000_000, received: 120_000_000))
        #expect(HoverJobs.subtitle(stopped, at: start + 30) == "Stopped after 30s · 120 of 256 MB")
        let done = try row(.succeeded, progress: 1, DownloadInfo(isLarge: true, total: 256_000_000, received: 256_000_000))
        #expect(HoverJobs.subtitle(done, at: start + 30) == "Finished in 30s")
    }

    @Test func theCardOfADownloadSaysItToo() throws {
        let model = HubModel(defaults: try #require(UserDefaults(suiteName: "Size-" + UUID().uuidString)), clock: { 0 })
        func card(_ eta: Date?, _ info: DownloadInfo, _ progress: Double?) -> NotchEvent {
            NotchEvent(running: Activity(source: DownloadInfo.localSource, id: UUID().uuidString.lowercased(), seq: 1, title: "x", state: .running,
                                         progress: progress, eta: eta, startedAt: start, updatedAt: start + 30, download: info),
                       progress: progress, model: model, now: start + 30)
        }
        let known = card(start + 150, DownloadInfo(isLarge: true, total: 256_000_000, received: 120_000_000), 0.47)
        #expect(known.subtitle == "120 of 256 MB · about 2 min left" && known.text == "47%")
        #expect(card(nil, DownloadInfo(isLarge: true, received: 120_000_000), nil).subtitle == "120 MB so far")
    }
}
