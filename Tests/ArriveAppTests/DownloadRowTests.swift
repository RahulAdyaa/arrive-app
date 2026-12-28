import ArriveIPC
import HubCore
import Testing
import Foundation
@testable import Arrive

/// A running download has its own row with a bar, also beside agents.
@MainActor struct DownloadRowTests {
    private let now = Date()

    private func model(_ agents: Int, music: Bool = false) throws -> HubModel {
        let defaults = try #require(UserDefaults(suiteName: "DownloadRow-" + UUID().uuidString))
        defaults.set(["claude"], forKey: "agentProviders")
        defaults.set(music, forKey: "showMusic")
        let model = HubModel(defaults: defaults, clock: { 0 })
        for n in 0..<agents { model.agents.receive(try AgentPacket(provider: .claude, session: "\(n)", event: "UserPromptSubmit", project: "made-up")) }
        if music { model.setSong(MusicTrack(source: .spotify, title: "Made up", artist: "Nobody", isPlaying: true, canControl: true)) }
        return model
    }

    private func job(_ title: String, source: String = DownloadInfo.localSource, id: String = UUID().uuidString.lowercased(), seq: Int = 1,
                     _ state: ActivityState = .running, part: Double? = 0.31, download: Bool = true) -> Activity {
        Activity(source: source, id: id, seq: seq, title: title, state: state, progress: part, eta: state == .running ? now + 1860 : nil,
                 startedAt: now - 60, updatedAt: now,
                 download: download ? DownloadInfo(isLarge: true, total: 8_216_000_000, received: 2_547_000_000) : nil)
    }

    @Test func besideAgentsItKeepsItsBar() throws {
        let model = try model(1)
        defer { model.stop() }
        let film = job("holiday-film.mkv")
        try model.accept(film)
        let peek = NotchPeek(model: model)
        #expect(peek.download?.id == film.key && peek.download?.showsBar == true && peek.download?.progress == 0.31)
        #expect(peek.download?.downloadLine(at: now) == "2.5 of 8.2 GB · 31 min left")
        #expect(peek.agents.count == 1 && peek.rows.isEmpty && peek.more == 0)
        // It isn't said a second time in the small line below.
        try model.accept(job("make", source: "cli", download: false))
        #expect(NotchPeek(model: model).rows.map(\.title) == ["make"] && NotchPeek(model: model).more == 0)
        try model.accept(job("second.zip"))
        #expect(NotchPeek(model: model).more == 1)
    }

    @Test(arguments: [false, true]) func itNeverMakesTheNotchTooHigh(_ music: Bool) throws {
        for agents in 1...5 {
            for jobs in 0...3 {
                let model = try model(agents, music: music)
                defer { model.stop() }
                for n in 0..<jobs { try model.accept(job("job \(n)", source: "cli", download: false)) }
                try model.accept(job("film.mkv"))
                model.agents.usage.configure([.claude])
                for usage in [false, true] {
                    if usage { model.agents.usage.receive(.claude, UsageSnapshot(fiveHour: UsageWindow(usedPercent: 35, resetsAt: now + 4300), weekly: nil)) }
                    let peek = NotchPeek(model: model)
                    #expect(peek.height <= NotchPeek.maximumHeight && peek.download != nil && !peek.agents.isEmpty, "\(agents) \(jobs) \(usage)")
                    #expect(peek.agents.count + peek.extraAgents == agents && peek.rows.count + peek.more == jobs)
                }
            }
        }
    }

    /// Nothing moves under the pointer when it ends.
    @Test func theOpenNotchKeepsItsRowUntilItCloses() throws {
        let model = try model(2)
        defer { model.stop() }
        let film = job("film.mkv")
        try model.accept(film)
        let open = NotchPeek(model: model)
        try model.accept(job("film.mkv", id: film.id, seq: 2, .succeeded, part: 1))
        let ended = NotchPeek(model: model, keeping: open.layout)
        #expect(ended.height == open.height && ended.download?.id == film.key && ended.download?.downloadLine(at: now) == JobStatus.succeeded.label)
        #expect(NotchPeek(model: model).download == nil && NotchPeek(model: model).rows.first?.id == film.key)
    }

    @Test func withoutAFileNameItSaysWhoDownloads() throws {
        let model = try model(0)
        defer { model.stop() }
        let file = job("Download", source: DownloadInfo.source), named = job("film.mkv", source: DownloadInfo.source)
        for one in [file, named] {
            model.setOrigin(one.key, SourceApp(pid: 1, name: "Brave Browser", bundle: "com.brave.Browser"))
            try model.accept(one)
        }
        let rows = NotchPeek(model: model).rows
        let row = try #require(rows.first { $0.id == file.key }), other = try #require(rows.first { $0.id == named.key })
        #expect(row.title == "Download from Brave Browser" && !row.isNamed && row.appBundle == "com.brave.Browser")
        #expect(other.title == "film.mkv" && other.isNamed)
    }

    @Test(arguments: [(0.4, "1 sec left"), (59, "59 sec left"), (1860, "31 min left"), (3599, "1 hr left"), (3600, "1 hr left"), (5400, "1 hr 30 min left"),
                      (38_599, "11 hr left"), (97_030, "More than a day left")] as [(Double, String)])
    func theTimeLeftIsRounded(_ seconds: Double, _ text: String) { #expect(JobPresentation.left(seconds) == text) }

    @Test func aPausedOneSaysSo() throws {
        let model = try model(0)
        defer { model.stop() }
        try model.accept(Activity(source: DownloadInfo.source, id: UUID().uuidString.lowercased(), seq: 1, title: "film.mkv", state: .running, progress: 0.31,
                                  eta: now + 60, startedAt: now - 60, updatedAt: now,
                                  download: DownloadInfo(isLarge: true, paused: true, total: 8_216_000_000, received: 2_547_000_000)))
        let row = try #require(NotchPeek(model: model).rows.first)
        #expect(row.isHeld && row.downloadLine(at: now) == "Resume in Chrome · 2.5 of 8.2 GB")
    }
}
