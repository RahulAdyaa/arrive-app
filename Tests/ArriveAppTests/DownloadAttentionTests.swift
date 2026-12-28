import Foundation
import HubCore
import Testing
@testable import Arrive
@testable import ArriveChromeHost

@MainActor
struct DownloadAttentionTests {
    private let suite = "DownloadAttention-" + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func frame(_ prior: Activity? = nil, _ state: ActivityState = .running,
                       after elapsed: TimeInterval = 0, progress: Double? = nil,
                       large: Bool? = nil, name: String? = nil, paused: Bool = false,
                       end: TimeInterval? = nil) -> Activity {
        Activity(source: DownloadInfo.source, id: prior?.id ?? UUID().uuidString.lowercased(),
                 seq: (prior?.seq ?? 0) + 1, title: name ?? prior?.title ?? "Report.pdf",
                 state: state, progress: progress, startedAt: start, updatedAt: start.addingTimeInterval(elapsed),
                 download: DownloadInfo(isLarge: large ?? prior?.download?.isLarge ?? false,
                                        paused: paused, endedAt: end.map(start.addingTimeInterval)))
    }

    // Drive the actual native parser and v1 codec, so the tests exercise the
    // byte threshold as well as the model without transferring 200 MB.
    private func transfer(bytes: Int, to model: HubModel) throws {
        let id = UUID().uuidString.lowercased()
        let ms = Int(start.timeIntervalSince1970) * 1_000
        for step in 0...4 {
            let update = ms + step * 250
            var raw: [String: Any] = [
                "v": 1, "type": "download", "id": id, "seq": step + 1, "startedAt": ms,
                "updatedAt": update, "state": step == 4 ? "complete" : "in_progress",
                "bytesReceived": bytes * step / 4, "totalBytes": bytes, "eta": NSNull(),
                "paused": false, "canResume": false, "cancelled": false, "exists": true
            ]
            if step == 4 { raw["endedAt"] = update }
            let job = try Download.activity(JSONSerialization.data(withJSONObject: raw), now: start.addingTimeInterval(1))
            let decoded = try Wire.decodeActivity(JSONEncoder().encode(job), source: DownloadInfo.source)
            try model.accept(decoded)
            let duplicate = try model.accept(decoded)
            #expect(!duplicate)
        }
    }

    @Test func quickSuccessStaysInHoverWithoutAnEventOrBannerEvenAfterReconnect() throws {
        var now: TimeInterval = 0
        let model = HubModel(defaults: defaults, clock: { now })
        defer { model.stop() }
        model.onEvent = { _ in Issue.record("Quick download stretched the notch") }
        model.onAlert = { _ in Issue.record("Quick download alerted") }
        try transfer(bytes: 1_000_000, to: model)
        // The producer was offline at completion. The later update is not a 60 s transfer.
        try model.accept(frame(nil, .succeeded, after: 60, progress: 1, end: 1))
        now = 10
        model.tick()
        let rows = NotchPeek(model: model).rows
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.status == .succeeded && $0.end == start.addingTimeInterval(1) })
    }

    @Test func largeDownloadShowsStartQuartersAndDoneExactlyOnce() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [String](), alerts = 0
        model.onEvent = { events.append($0.text) }
        model.onAlert = { _ in alerts += 1 }
        try transfer(bytes: 200_000_000, to: model)
        #expect(events == ["0%", "25%", "50%", "75%", "Done"])
        #expect(alerts == 1)
    }

    @Test func smallTransferPromotesOnTickAndSkipsPastQuarters() throws {
        var now: TimeInterval = 0
        let model = HubModel(defaults: defaults, clock: { now })
        defer { model.stop() }
        var events = [String]()
        model.onEvent = { events.append($0.text) }
        let job = frame(after: 2, progress: 0.61)
        try model.accept(job)
        now = 2.99
        model.tick()
        #expect(events.isEmpty)
        now = 3
        model.tick()
        model.tick()
        #expect(events == ["61%"])
        let later = frame(job, after: 6, progress: 0.75)
        try model.accept(later)
        try model.accept(frame(later, .succeeded, after: 7))
        #expect(events == ["61%", "75%", "Done"])
    }

    @Test func unchangedHeartbeatOrNewSizePromotesUnknownTotalsWithoutInventingZero() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [NotchEvent]()
        model.onEvent = { events.append($0) }
        let slow = frame()
        let unknown = frame()
        try model.accept(slow)
        try model.accept(unknown)
        #expect(events.isEmpty)
        try model.accept(frame(slow, after: 5))
        try model.accept(frame(unknown, after: 1, large: true))
        #expect(events.map(\.key) == [slow.key, unknown.key])
        #expect(events.allSatisfy { $0.progress == nil && $0.text == "Live" && $0.symbol == "arrow.down" })
    }

    @Test func immediateFailuresAlertAndCancelledOrLostJobsNeverPromote() throws {
        var now: TimeInterval = 0
        let model = HubModel(defaults: defaults, clock: { now })
        defer { model.stop() }
        var events = [NotchEvent.Kind](), alerts = 0
        model.onEvent = { events.append($0.kind) }
        model.onAlert = { _ in alerts += 1 }
        let cancelled = frame(progress: 0)
        try model.accept(cancelled)
        try model.accept(frame(cancelled, .cancelled, after: 1))
        try model.accept(frame(nil, .failed, after: 1))
        try model.accept(frame(progress: 0.5))
        now = 31
        model.tick()
        #expect(events == [.failed])
        #expect(alerts == 1)
    }

    @Test func explicitGroupHasOneOutcomeEvenForTwoQuickDownloads() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [NotchEvent.Kind](), alerts = [HubAlert]()
        model.onEvent = { events.append($0.kind) }
        model.onAlert = { alerts.append($0) }
        let first = frame(), second = frame()
        try model.accept(first)
        try model.accept(second)
        model.waitForSelection()
        try model.accept(frame(first, .succeeded, after: 1))
        #expect(events.isEmpty && alerts.isEmpty)
        try model.accept(frame(second, .succeeded, after: 2))
        #expect(events == [.ready])
        #expect(alerts == [.allReady(2)])
    }

    @Test func namesAreOptionalAcrossRowsEventsAndAccessibilityButNeverEnterBanners() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop(); defaults.removePersistentDomain(forName: suite) }
        let a = frame(name: "Report.pdf"), b = frame(name: "Audio.wav")
        try model.accept(a)
        try model.accept(b)
        #expect(model.showDownloadFileNames && model.displayName(a) == a.title)
        #expect(model.notificationContent(for: .succeeded(a)).body == "Download")
        #expect(model.notificationContent(for: .failed(b)).body == "Download")
        model.toggleDownloadFileNames()
        let restored = HubModel(defaults: defaults)
        defer { restored.stop() }
        #expect(!restored.showDownloadFileNames)
        let hidden = NotchPeek(model: model).rows
        #expect(hidden.allSatisfy { $0.title == "Download" && !$0.spokenLabel(at: start).contains(".") })
        #expect(Set(hidden.compactMap(\.runNumber)) == [1, 2])
        #expect(Set(hidden.map(\.revealLabel)) == ["Reveal Download, Run 1 in Finder",
                                                  "Reveal Download, Run 2 in Finder"])
        let originalNumber = model.runNumber(a)
        let paused = frame(a, after: 1, name: "Final.pdf", paused: true)
        try model.accept(paused)
        #expect(model.runNumber(paused) == originalNumber)
        #expect(paused.downloadDetail == "Resume in Chrome")
        #expect(frame(name: "Download paused").downloadDetail == nil)
        model.waitForSelection()
        var event: NotchEvent?, alert: HubAlert?
        model.onEvent = { event = $0 }
        model.onAlert = { alert = $0 }
        try model.accept(frame(paused, .succeeded, after: 2))
        try model.accept(frame(b, .failed, after: 3))
        let combined = try #require(event)
        #expect(combined.kind == .stopped && !combined.subtitle.contains("."))
        let failure = try #require(alert)
        model.toggleDownloadFileNames()
        #expect(model.notificationContent(for: failure).title == "Download failed")
        #expect(model.displayName(paused) == "Final.pdf")
        #expect(model.runNumber(paused) == nil)
    }
}
