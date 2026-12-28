import ArriveIPC
import Foundation
import HubCore
import SwiftUI
import Testing
@testable import Arrive

@MainActor
struct NotchEventTests {
    private let defaults = UserDefaults(suiteName: "NotchEvents-" + UUID().uuidString)!
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func job(_ state: ActivityState, source: String = "cli", title: String = "make",
                     replacing prior: Activity? = nil, progress: Double? = nil,
                     eta: Date? = nil, elapsed: TimeInterval = 0) -> Activity {
        Activity(source: prior?.source ?? source, id: prior?.id ?? UUID().uuidString.lowercased(),
                 seq: (prior?.seq ?? 3) + 1, title: prior?.title ?? title, state: state,
                 progress: progress, eta: eta, startedAt: start, updatedAt: start.addingTimeInterval(elapsed))
    }

    @Test func eventAppearanceAndTiming() {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        let running = job(.running, progress: 0.62, eta: start.addingTimeInterval(70))
        let event = NotchEvent(running: running, progress: 0.62, model: model, now: start)
        #expect(event.text == "62%" && event.subtitle == "About 1 min left")
        #expect(event.color == .blue && event.hold == 2 && event.pill == nil)
        let done = NotchEvent(.succeeded(job(.succeeded, elapsed: 252)), model: model)
        #expect(done.text == "Done" && done.subtitle == "Finished in 4m 12s")
        #expect(done.color == .green && done.symbol == "checkmark" && done.pill == "Show")
        #expect(done.hold == 2.5 && !done.important)
        let failed = NotchEvent(.failed(job(.failed, elapsed: 68)), model: model)
        #expect(failed.text == "Failed" && failed.subtitle == "Failed after 1m 8s")
        #expect(failed.symbol == "xmark" && failed.pill == nil && failed.color == .red)
        #expect(failed.hold == 4 && failed.important)
        let stopped = NotchEvent(kind: .stopped, title: "Stopped", subtitle: "", segments: [true, false])
        #expect(stopped.text == "1 of 2" && stopped.symbol == "exclamationmark" && stopped.color == .red)
        #expect(stopped.important && stopped.pill == nil)
    }

    @Test(arguments: ["cli", "files", "cli.zsh"])
    func milestonesOncePerExplicitJob(source: String) throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [NotchEvent]()
        model.onEvent = { [weak model] event in
            #expect(model?.showNotch == true)
            events.append(event)
        }
        var frame = job(.running, source: source, progress: 0)
        try model.accept(frame)
        for progress: Double? in [0, 0.24, 0.25, 0.26, 0.19, 0.25, 0.50, nil, 0.51, 0.75, 1] {
            frame = job(.running, replacing: frame, progress: progress)
            try model.accept(frame)
            let replay = try model.accept(frame)
            #expect(!replay)
        }
        let end = job(.succeeded, replacing: frame)
        try model.accept(end)
        try model.accept(end)
        let expected = source == "cli.zsh" ? [] : ["0%", "25%", "50%", "75%", "Done"]
        #expect(events.map(\.text) == expected)
        #expect(events.allSatisfy { $0.key == end.key })
    }

    @Test func unmeasuredJobsStayQuietAndSkippedQuartersDoNotBurst() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [NotchEvent]()
        model.onEvent = { events.append($0) }
        let unmeasured = job(.running)
        try model.accept(unmeasured)
        let firstReading = job(.running, replacing: unmeasured, progress: 0.12)
        try model.accept(firstReading)
        #expect(events.isEmpty)
        let jump = job(.running, replacing: firstReading, progress: 0.62)
        try model.accept(jump)
        let other = job(.running, progress: 0.62)
        try model.accept(other)
        try model.accept(job(.running, replacing: other, progress: 0.65))
        try model.accept(job(.running, replacing: jump, progress: 0.77))
        #expect(events.map(\.text) == ["62%", "62%", "77%"])
        #expect(events.map(\.key) == [jump.key, other.key, jump.key])
    }

    @Test func firstTerminalSnapshotDoesNotInventAStart() throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [NotchEvent]()
        model.onEvent = { events.append($0) }
        let failure = job(.failed, source: "cli.zsh")
        try model.accept(failure)
        try model.accept(failure)
        try model.accept(job(.cancelled))
        try model.accept(job(.succeeded, source: "cli.zsh"))
        try model.accept(job(.succeeded))
        #expect(events.map(\.kind) == [.failed, .done])
    }

    @Test(arguments: [ActivityState.succeeded, .cancelled, .failed])
    func groupProgressIsLocalAndOnlyTheOutcomeAlerts(lastState: ActivityState) throws {
        let model = HubModel(defaults: defaults)
        defer { model.stop() }
        var events = [NotchEvent]()
        var alerts = [HubAlert]()
        model.onEvent = { events.append($0) }
        model.onAlert = { alerts.append($0) }
        let first = job(.running, title: "npm test")
        let last = job(.running, source: "cli.zsh")
        try model.accept(first)
        try model.accept(last)
        model.waitForSelection()
        let ready = job(.succeeded, replacing: first)
        try model.accept(ready)
        try model.accept(ready)
        #expect(alerts.isEmpty)
        #expect(events.map(\.kind) == [.group])
        #expect(events.first?.text == "1 of 2")
        #expect(events.first?.subtitle == "npm test ready · make running")
        #expect(events.first?.segments == [true, false])
        #expect(events.first?.symbol == "hourglass" && events.first?.color == .orange)
        let end = job(lastState, replacing: last)
        try model.accept(end)
        try model.accept(end)
        let result: NotchEvent.Kind = lastState == .succeeded ? .ready : .stopped
        #expect(events.map(\.kind) == [.group, result])
        #expect(events.last?.segments == [true, lastState == .succeeded])
        #expect(events.last?.symbol == (lastState == .succeeded ? "checkmark" : "exclamationmark"))
        #expect(events.last?.color == (lastState == .succeeded ? Color.green : Color.red))
        #expect(alerts.count == 1)
    }

    @Test func reconnectAndDismissalDoNotRestartAnActivity() throws {
        var now: TimeInterval = 0
        let model = HubModel(defaults: defaults, clock: { now })
        defer { model.stop() }
        var events = [NotchEvent]()
        model.onEvent = { events.append($0) }
        let first = job(.running, progress: 0.25)
        try model.accept(first)
        now += HubStore.lostAfter
        model.tick()
        let restored = job(.running, replacing: first, progress: 0.25)
        try model.accept(restored)
        now += HubStore.lostAfter
        model.tick()
        model.dismiss([first.key])
        let hidden = job(.running, replacing: restored, progress: 0.76)
        try model.accept(hidden)
        try model.accept(job(.failed, replacing: hidden))
        #expect(model.visible.isEmpty)
        #expect(events.map(\.text) == ["25%"])
    }

    @Test func viewLogRequiresAPrivateCaptureForTheExplicitWrapper() throws {
        let model = HubModel(defaults: defaults)
        let paths = try HubPaths(directory: URL(fileURLWithPath: "/private/tmp/arrive-log-" + UUID().uuidString))
        let files = FileManager.default
        defer { model.stop(); try? files.removeItem(at: paths.directory) }
        model.paths = paths
        for source in ["cli", "cli.zsh", "custom"] {
            let failed = job(.failed, source: source)
            let file = paths.directory.appendingPathComponent("stderr-\(failed.id).txt")
            try Data("sample error".utf8).write(to: file)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let event = NotchEvent(.failed(failed), model: model)
            #expect(event.pill == (source == "cli" ? "View Log" : nil))
            #expect(!event.subtitle.contains("sample error"))
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            #expect(NotchEvent(.failed(failed), model: model).pill == nil)
        }
    }
}
